using System.Text.Json;
using Microsoft.AspNetCore.Http;
using Xunit;

namespace PhoneBox.Agent.Tests;

public sealed class SidePaneTests
{
    [Fact]
    public void SidePane_OffByDefault_AndHelperPathRedactedFromPublicConfig()
    {
        var cfg = new AgentConfig();
        Assert.False(cfg.SidePane.Enabled);
        Assert.Equal(7337, cfg.SidePane.Port);
        Assert.Equal("extend", cfg.SidePane.Mode);
        Assert.Equal("right", cfg.SidePane.Position);

        cfg.SidePane.HelperPath = "/Users/example/secret/SidePaneHelper";
        cfg.Shortcuts.Add(new Shortcut { Id = "sidepane", Label = "Second Screen", Cmd = PhoneDevices.SidePaneCmd });

        var json = JsonSerializer.Serialize(cfg.ToPublic(), ConfigStore.WriteOpts);
        Assert.DoesNotContain("HelperPath", json, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("/Users/example/secret/SidePaneHelper", json, StringComparison.Ordinal);

        using var doc = JsonDocument.Parse(json);
        var sc = doc.RootElement.GetProperty("shortcuts")[0];
        Assert.True(sc.GetProperty("toggle").GetBoolean());
        var sp = doc.RootElement.GetProperty("sidePane");
        Assert.False(sp.GetProperty("enabled").GetBoolean());
        Assert.Equal(7337, sp.GetProperty("port").GetInt32());
    }

    [Fact]
    public void SidePane_ConfigNormalize_ClampsPortAndSanitizesModeAndPosition()
    {
        var tmp = Path.Combine(Path.GetTempPath(), $"phonebox-sidepane-{Guid.NewGuid():N}.json");
        try
        {
            var store = new ConfigStore(tmp);
            var err = store.Save("""
                {
                  "sidePane": {
                    "enabled": true,
                    "port": 80,
                    "mode": "bogus",
                    "position": "UP",
                    "helperPath": "   "
                  }
                }
                """);
            Assert.Null(err);
            var sp = store.Get().SidePane;
            Assert.True(sp.Enabled);
            Assert.Equal(1024, sp.Port);
            Assert.Equal("extend", sp.Mode);
            Assert.Equal("right", sp.Position);
            Assert.Null(sp.HelperPath);
        }
        finally
        {
            if (File.Exists(tmp)) File.Delete(tmp);
            if (File.Exists(tmp + ".bak")) File.Delete(tmp + ".bak");
        }
    }

    [Fact]
    public void Lan_AllowsSidePaneStopOnly_KeepsStatusAndToggleLocal()
    {
        Assert.True(Lan.AllowedOverLan(new PathString("/api/sidepane/stop")));
        Assert.False(Lan.AllowedOverLan(new PathString("/api/sidepane")));
        Assert.False(Lan.AllowedOverLan(new PathString("/api/sidepane/toggle")));
    }

    [Fact]
    public void PhoneDevices_RecognizesSidePaneBuiltinCommand()
    {
        Assert.True(PhoneDevices.IsCommand(PhoneDevices.SidePaneCmd));
        Assert.Equal("builtin:sidepane", PhoneDevices.SidePaneCmd);
    }
}
