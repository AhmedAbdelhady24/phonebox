namespace PhoneBox.Agent;

/// <summary>
/// Phone-linked hardware features as seen from the phone: their state in /api/state and the built-in shortcut commands
/// that act on them, so the panel needs no new widget:
/// <list type="bullet">
/// <item><c>builtin:phone-mic</c>: toggles mute (args "mute" / "unmute" set it); as a toggle key it shows on while live.</item>
/// <item><c>builtin:sidepane</c>: toggles the macOS SidePane second screen (args "start" / "on" or "stop" / "off" set it); as a toggle key it shows on while streaming.</item>
/// </list>
/// Set once by Program; null in tests and on platforms without them.
/// </summary>
public static class PhoneDevices
{
    public const string MicCmd = "builtin:phone-mic";
    public const string SidePaneCmd = "builtin:sidepane";

    public static PhoneMic? Mic { get; set; }
    public static SidePaneService? SidePane { get; set; }

    public static bool IsCommand(string? cmd) => cmd is MicCmd or SidePaneCmd;

    /// <summary>Runs one of the commands; throws with a message for the phone when it cannot.</summary>
    public static void Run(string cmd, string? args)
    {
        switch (cmd)
        {
            case MicCmd:
                if (Mic is not { Enabled: true } mic) throw new InvalidOperationException("the phone mic is off in the agent's settings");
                switch ((args ?? "").Trim().ToLowerInvariant())
                {
                    case "mute": mic.SetMuted(true); break;
                    case "unmute": mic.SetMuted(false); break;
                    default: mic.Toggle(); break;
                }
                break;

            case SidePaneCmd:
                if (SidePane is not { Enabled: true } sp) throw new InvalidOperationException("second screen (SidePane) is off in the agent's settings");
                string? err = (args ?? "").Trim().ToLowerInvariant() switch
                {
                    "start" or "on" => sp.Start(),
                    "stop" or "off" => StopSidePane(sp),
                    _ => sp.Toggle(),
                };
                if (err is not null) throw new InvalidOperationException(err);
                break;
        }
    }

    private static string? StopSidePane(SidePaneService sp) { sp.Stop(); return null; }

    /// <summary>A toggle key's state: the mic counts as on while it is live and not muted.</summary>
    public static bool? MicOn => Mic is { Enabled: true } m ? m.State == "live" && !m.Muted : null;

    /// <summary>A toggle key's state: SidePane counts as on while the macOS helper is running.</summary>
    public static bool? SidePaneOn => SidePane is { Enabled: true } sp ? sp.Active : null;
}
