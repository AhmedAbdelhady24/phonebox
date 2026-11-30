using System.Diagnostics;
using System.Text.Json;

namespace PhoneBox.Agent;

/// <summary>
/// Manages the embedded macOS SidePane second-screen helper (CGVirtualDisplay + ScreenCaptureKit + VideoToolbox).
/// Controlled by the <c>builtin:sidepane</c> shortcut (ID-only from the phone) and local-only settings endpoints.
/// Off by default; never runs off macOS, and never starts a shell.
/// </summary>
public sealed class SidePaneService(ConfigStore cfg, PushStore push, ILogger<SidePaneService> log) : IHostedService, IDisposable
{
    private readonly Lock _lock = new();
    private Process? _proc;
    private string? _lastError;

    /// <summary>True when macOS and Settings › General › Second screen (SidePane) is turned on.</summary>
    public bool Enabled => OperatingSystem.IsMacOS() && cfg.Get().SidePane.Enabled;

    /// <summary>True while the SidePane helper process is running.</summary>
    public bool Active
    {
        get
        {
            lock (_lock) return _proc is { HasExited: false };
        }
    }

    public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StopAsync(CancellationToken cancellationToken)
    {
        Stop(emitEvent: false);
        return Task.CompletedTask;
    }

    public void Dispose() => Stop(emitEvent: false);

    /// <summary>Stops the helper if the user turned SidePane off in settings.</summary>
    public void SettingsSaved()
    {
        if (!Enabled && Active) Stop();
    }

    /// <summary>Toggles SidePane on or off. Returns an error message, or null on success.</summary>
    public string? Toggle()
    {
        if (Active) { Stop(); return null; }
        return Start();
    }

    /// <summary>Starts the macOS SidePane helper and tells connected phones to open the streaming view.</summary>
    public string? Start()
    {
        if (!OperatingSystem.IsMacOS())
            return "Second screen (SidePane) is only supported on macOS.";

        var sc = cfg.Get().SidePane;
        if (!sc.Enabled)
            return "Second screen (SidePane) is off in the agent's settings.";

        var helperPath = FindHelper(sc.HelperPath, cfg.DataDir);
        if (helperPath is null)
        {
            var msg = "SidePaneHelper binary not found. Build macos/SidePaneHelper with `swift build -c release` or set sidePane.helperPath.";
            lock (_lock) _lastError = msg;
            return msg;
        }

        lock (_lock)
        {
            if (_proc is { HasExited: false })
            {
                EmitState(active: true, sc);
                return null;
            }

            var psi = new ProcessStartInfo(helperPath)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            };
            psi.ArgumentList.Add("--port");
            psi.ArgumentList.Add(sc.Port.ToString());
            psi.ArgumentList.Add("--mode");
            psi.ArgumentList.Add(sc.Mode);
            psi.ArgumentList.Add("--position");
            psi.ArgumentList.Add(sc.Position);
            psi.ArgumentList.Add("--codec");
            psi.ArgumentList.Add(sc.PreferHevc ? "hevc" : "h264");
            if (sc.BatterySaver) psi.ArgumentList.Add("--battery-saver");

            try
            {
                var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
                p.OutputDataReceived += (_, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) log.LogInformation("SidePane: {Line}", e.Data); };
                p.ErrorDataReceived += (_, e) =>
                {
                    if (string.IsNullOrWhiteSpace(e.Data)) return;
                    log.LogWarning("SidePane: {Line}", e.Data);
                    lock (_lock) _lastError = e.Data;
                };
                p.Exited += (_, _) =>
                {
                    bool owned;
                    lock (_lock)
                    {
                        owned = ReferenceEquals(_proc, p);
                        if (owned) _proc = null;
                    }
                    if (owned)
                    {
                        p.Dispose();
                        EmitState(active: false, cfg.Get().SidePane);
                        StateSignal.Poke();
                    }
                };

                if (!p.Start())
                {
                    p.Dispose();
                    _lastError = "Could not start SidePaneHelper.";
                    return _lastError;
                }
                p.BeginOutputReadLine();
                p.BeginErrorReadLine();
                _proc = p;
                _lastError = null;
            }
            catch (Exception ex)
            {
                _lastError = ex.Message;
                log.LogWarning("SidePane start failed: {Msg}", ex.Message);
                return ex.Message;
            }
        }

        EmitState(active: true, sc);
        StateSignal.Poke();
        return null;
    }

    /// <summary>Stops the SidePane helper and tells connected phones to return to the PhoneBox panel.</summary>
    public void Stop(bool emitEvent = true)
    {
        Process? toStop;
        lock (_lock)
        {
            toStop = _proc;
            _proc = null;
        }

        if (toStop is not null)
        {
            try
            {
                if (!toStop.HasExited)
                {
                    // Send SIGTERM first on macOS so SidePaneHelper runs its clean shutdown (tearing down virtual display + adb reverse).
                    if (OperatingSystem.IsMacOS())
                    {
                        try
                        {
                            using var term = Process.Start(new ProcessStartInfo("/bin/kill")
                            {
                                UseShellExecute = false,
                                CreateNoWindow = true,
                                ArgumentList = { "-TERM", toStop.Id.ToString() },
                            });
                            term?.WaitForExit(500);
                        }
                        catch { }
                    }
                    if (!toStop.WaitForExit(1500) && !toStop.HasExited)
                    {
                        toStop.Kill(entireProcessTree: true);
                        toStop.WaitForExit(1500);
                    }
                }
            }
            catch { }
            finally { toStop.Dispose(); }
        }

        if (emitEvent)
        {
            EmitState(active: false, cfg.Get().SidePane);
            StateSignal.Poke();
        }
    }

    private void EmitState(bool active, SidePaneConfig sc)
    {
        var payload = active
            ? JsonSerializer.SerializeToElement(new { active = true, port = sc.Port, preferHevc = sc.PreferHevc, batterySaver = sc.BatterySaver })
            : JsonSerializer.SerializeToElement(new { active = false });
        push.Emit("sidepane", payload);
    }

    /// <summary>Local-only status snapshot for Settings › General › Second screen (SidePane).</summary>
    public object Snapshot()
    {
        var sc = cfg.Get().SidePane;
        string? err;
        bool active;
        lock (_lock) { err = _lastError; active = _proc is { HasExited: false }; }
        return new
        {
            supported = OperatingSystem.IsMacOS(),
            enabled = sc.Enabled,
            active,
            port = sc.Port,
            mode = sc.Mode,
            position = sc.Position,
            helperFound = OperatingSystem.IsMacOS() && FindHelper(sc.HelperPath, cfg.DataDir) is not null,
            error = err,
        };
    }

    /// <summary>Phone-safe status for /api/state (never includes local file paths).</summary>
    public object? PhoneState()
    {
        if (!Enabled) return null;
        var sc = cfg.Get().SidePane;
        return new { active = Active, port = sc.Port };
    }

    /// <summary>Locates the SidePaneHelper binary on disk: configured override, beside the agent, in the config folder, or in the repo build directory.</summary>
    internal static string? FindHelper(string? configuredPath, string? configDir = null)
    {
        if (!string.IsNullOrWhiteSpace(configuredPath))
        {
            var expanded = Shortcuts.Home(configuredPath.Trim());
            if (File.Exists(expanded)) return Path.GetFullPath(expanded);
        }

        var candidates = new List<string>
        {
            Path.Combine(AppContext.BaseDirectory, "SidePaneHelper"),
            Path.Combine(AppContext.BaseDirectory, "macos", "SidePaneHelper", ".build", "release", "SidePaneHelper"),
        };
        if (!string.IsNullOrWhiteSpace(configDir))
            candidates.Add(Path.Combine(configDir, "SidePaneHelper"));

        // Dev checkout: walk up from BaseDirectory or CWD to find macos/SidePaneHelper/.build/{release,debug}/SidePaneHelper
        foreach (var root in new[] { AppContext.BaseDirectory, Directory.GetCurrentDirectory() })
        {
            var dir = new DirectoryInfo(root);
            for (var depth = 0; depth < 6 && dir is not null; depth++, dir = dir.Parent)
            {
                candidates.Add(Path.Combine(dir.FullName, "macos", "SidePaneHelper", ".build", "release", "SidePaneHelper"));
                candidates.Add(Path.Combine(dir.FullName, "macos", "SidePaneHelper", ".build", "debug", "SidePaneHelper"));
            }
        }

        return candidates.FirstOrDefault(File.Exists);
    }
}
