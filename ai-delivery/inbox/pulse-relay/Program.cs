// PulseRelay — a Bluetooth LE diagnostic and pulse-relay tool.
//
// The problem it exists for: a controller sends a one-way Bluetooth command
// (for example "start" to gym chairs) and the link is weak or noisy, so the
// receiving device often never gets a clean message. Two halves:
//
//   scan   — See every BLE device in range with live signal strength (RSSI),
//            packet counts and jitter. Stand in the room, watch the numbers,
//            and find where the link falls apart. This is the diagnostic.
//
//   pulse  — Broadcast a one-way pulse (a BLE advertisement carrying a small
//            payload). No pairing, no connection, fire-and-forget.
//
//   relay  — Listen for a pulse signature and re-broadcast it at full local
//            power. The relay box sits near the receivers; it hears the weak
//            original once and shouts it cleanly the last few feet.
//
// Modes:
//   PulseRelay scan  [--seconds N] [--log file.csv]
//   PulseRelay pulse [--seconds N] [--command HEXBYTE]
//   PulseRelay relay [--learn] [--config relay.json]
//
// Pulse payload (manufacturer data, CompanyId 0xFFFF = the Bluetooth SIG's
// testing/internal-use id, right for a prototype):
//   bytes: 'P' 'L' 'S' | version(1) | sequence(2, LE) | command(1)
// Default command byte: 0x01 (START). In relay "learn" mode the tool records
// whatever manufacturer payload it sees from a chosen device instead, so it
// can relay an existing controller's real signature, not just our own.

using System.Collections.Concurrent;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Advertisement;
using Windows.Storage.Streams;

namespace PulseRelay;

internal static class Program
{
    private const ushort PulseCompanyId = 0xFFFF;
    private static readonly byte[] PulseMagic = { (byte)'P', (byte)'L', (byte)'S' };

    private static async Task<int> Main(string[] args)
    {
        if (args.Length == 0)
        {
            // Double-clicked with no arguments: a console that prints help and
            // vanishes reads as broken. Offer a menu instead and stay open.
            return await RunMenu();
        }

        var opts = ParseOptions(args.Skip(1).ToArray());

        try
        {
            switch (args[0].ToLowerInvariant())
            {
                case "scan":
                    await RunScan(opts);
                    break;
                case "pulse":
                    await RunPulse(opts);
                    break;
                case "relay":
                    await RunRelay(opts);
                    break;
                default:
                    PrintUsage();
                    return 1;
            }
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"Error: {ex.Message}");
            Console.Error.WriteLine("Check: Bluetooth is on, the adapter supports BLE, " +
                                    "and (for pulse/relay) advertisement publishing.");
            return 2;
        }

        return 0;
    }

    // ---------------------------------------------------------------- scan

    private sealed class SeenDevice
    {
        public ulong Address;
        public string Name = "";
        public int LastRssi;
        public int MinRssi = int.MaxValue;
        public int MaxRssi = int.MinValue;
        public long RssiSum;
        public int Packets;
        public DateTimeOffset FirstSeen;
        public DateTimeOffset LastSeen;
        public List<Guid> Services = new();
        public ushort? ManufacturerId;
        public double AvgRssi => Packets == 0 ? 0 : (double)RssiSum / Packets;
        public int Jitter => Packets == 0 ? 0 : MaxRssi - MinRssi;
    }

    private static async Task RunScan(Dictionary<string, string> opts)
    {
        int seconds = OptInt(opts, "seconds", 0); // 0 = until Ctrl+C
        string? logPath = opts.GetValueOrDefault("log");
        var devices = new ConcurrentDictionary<ulong, SeenDevice>();

        using var logWriter = logPath is null
            ? null
            : new StreamWriter(logPath, append: true) { AutoFlush = true };
        if (logWriter is not null)
            await logWriter.WriteLineAsync("time,address,name,rssi");

        var watcher = new BluetoothLEAdvertisementWatcher
        {
            ScanningMode = BluetoothLEScanningMode.Active
        };
        watcher.Received += (_, e) =>
        {
            var d = devices.GetOrAdd(e.BluetoothAddress, a => new SeenDevice
            {
                Address = a,
                FirstSeen = e.Timestamp
            });
            lock (d)
            {
                if (!string.IsNullOrWhiteSpace(e.Advertisement.LocalName))
                    d.Name = e.Advertisement.LocalName;
                d.LastRssi = e.RawSignalStrengthInDBm;
                d.MinRssi = Math.Min(d.MinRssi, d.LastRssi);
                d.MaxRssi = Math.Max(d.MaxRssi, d.LastRssi);
                d.RssiSum += d.LastRssi;
                d.Packets++;
                d.LastSeen = e.Timestamp;
                if (e.Advertisement.ServiceUuids.Count > 0)
                    d.Services = e.Advertisement.ServiceUuids.ToList();
                if (e.Advertisement.ManufacturerData.Count > 0)
                    d.ManufacturerId = e.Advertisement.ManufacturerData[0].CompanyId;
            }
            logWriter?.WriteLine(
                $"{e.Timestamp:O},{FormatAddress(e.BluetoothAddress)}," +
                $"\"{e.Advertisement.LocalName}\",{e.RawSignalStrengthInDBm}");
        };
        watcher.Stopped += (_, _) => Console.WriteLine("[watcher stopped]");

        Console.WriteLine("Scanning (active). Ctrl+C stops.");
        watcher.Start();

        var started = DateTimeOffset.Now;
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; Environment.Exit(0); };
        while (await timer.WaitForNextTickAsync())
        {
            if (seconds > 0 && (DateTimeOffset.Now - started).TotalSeconds >= seconds)
                break;
            RenderScanTable(devices);
        }
        watcher.Stop();
    }

    private static void RenderScanTable(ConcurrentDictionary<ulong, SeenDevice> devices)
    {
        var rows = devices.Values.OrderByDescending(d => d.LastRssi).ToList();
        Console.Clear();
        Console.WriteLine($"{"DEVICE",-28} {"ADDRESS",-17} {"RSSI",5} {"AVG",5} {"JIT",4} {"PKTS",6}  LAST");
        Console.WriteLine(new string('-', 84));
        foreach (var d in rows)
        {
            var name = string.IsNullOrWhiteSpace(d.Name) ? "(unnamed)" : d.Name;
            if (name.Length > 27) name = name[..27];
            var ago = (DateTimeOffset.Now - d.LastSeen).TotalSeconds;
            Console.WriteLine(
                $"{name,-28} {FormatAddress(d.Address),-17} {d.LastRssi,5} " +
                $"{d.AvgRssi,5:F0} {d.Jitter,4} {d.Packets,6}  {ago,4:F0}s");
        }
        Console.WriteLine();
        Console.WriteLine("RSSI: higher (closer to 0) is stronger. JIT = jitter (max-min): " +
                          "a big spread on a still device is a noisy link.");
    }

    // ---------------------------------------------------------------- pulse

    private static async Task RunPulse(Dictionary<string, string> opts)
    {
        int seconds = OptInt(opts, "seconds", 5);
        byte command = OptByte(opts, "command", 0x01);
        var payload = BuildPulsePayload(sequence: 1, command);

        var publisher = MakePublisher(payload);
        Console.WriteLine($"Pulsing command 0x{command:X2} for {seconds}s...");
        publisher.Start();
        await Task.Delay(TimeSpan.FromSeconds(seconds));
        publisher.Stop();
        Console.WriteLine("Pulse done.");
    }

    private static byte[] BuildPulsePayload(ushort sequence, byte command)
    {
        var bytes = new byte[7];
        bytes[0] = PulseMagic[0];
        bytes[1] = PulseMagic[1];
        bytes[2] = PulseMagic[2];
        bytes[3] = 1; // version
        bytes[4] = (byte)(sequence & 0xFF);
        bytes[5] = (byte)(sequence >> 8);
        bytes[6] = command;
        return bytes;
    }

    private static BluetoothLEAdvertisementPublisher MakePublisher(byte[] payload)
    {
        var writer = new DataWriter();
        writer.WriteBytes(payload);
        var manufacturerData = new BluetoothLEManufacturerData
        {
            CompanyId = PulseCompanyId,
            Data = writer.DetachBuffer()
        };
        var advertisement = new BluetoothLEAdvertisement();
        advertisement.ManufacturerData.Add(manufacturerData);
        return new BluetoothLEAdvertisementPublisher(advertisement);
    }

    private static async Task StopPublisherAfter(
        BluetoothLEAdvertisementPublisher publisher, int seconds)
    {
        await Task.Delay(TimeSpan.FromSeconds(seconds));
        publisher.Stop();
    }

    // ---------------------------------------------------------------- relay

    private sealed class RelayConfig
    {
        public ushort CompanyId { get; set; } = PulseCompanyId;
        public string PayloadHexPrefix { get; set; } = "504C53"; // "PLS"
        public int ShoutSeconds { get; set; } = 3;
        public int DebounceSeconds { get; set; } = 5;
    }

    private static async Task RunRelay(Dictionary<string, string> opts)
    {
        string configPath = opts.GetValueOrDefault("config", "relay.json");
        bool learn = opts.ContainsKey("learn");

        RelayConfig config;
        if (File.Exists(configPath))
        {
            config = JsonSerializer.Deserialize<RelayConfig>(
                         await File.ReadAllTextAsync(configPath)) ?? new RelayConfig();
        }
        else
        {
            config = new RelayConfig();
        }

        if (learn)
        {
            config = await LearnSignature(configPath);
        }

        var prefix = Convert.FromHexString(config.PayloadHexPrefix);
        var lastShout = DateTimeOffset.MinValue;
        BluetoothLEAdvertisementPublisher? activePublisher = null;

        var watcher = new BluetoothLEAdvertisementWatcher
        {
            ScanningMode = BluetoothLEScanningMode.Active
        };
        watcher.Received += (sender, e) =>
        {
            foreach (var md in e.Advertisement.ManufacturerData)
            {
                if (md.CompanyId != config.CompanyId) continue;
                var data = md.Data.ToArray();
                if (!data.AsSpan().StartsWith(prefix)) continue;

                var now = DateTimeOffset.Now;
                if ((now - lastShout).TotalSeconds < config.DebounceSeconds) return;
                lastShout = now;

                Console.WriteLine(
                    $"[{now:HH:mm:ss}] Heard pulse from {FormatAddress(e.BluetoothAddress)} " +
                    $"at {e.RawSignalStrengthInDBm} dBm — re-shouting for {config.ShoutSeconds}s.");

                activePublisher?.Stop();
                activePublisher = MakePublisher(data);
                activePublisher.Start();
                _ = StopPublisherAfter(activePublisher, config.ShoutSeconds);
                return;
            }
        };

        Console.WriteLine($"Relaying signature company=0x{config.CompanyId:X4} " +
                          $"prefix={config.PayloadHexPrefix}. Ctrl+C stops.");
        watcher.Start();
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; Environment.Exit(0); };
        await Task.Delay(Timeout.Infinite);
        watcher.Stop();
    }

    // Learn mode: list devices that are broadcasting manufacturer data, let the
    // operator pick one while the controller is firing, and save its signature.
    // This is how the relay learns an existing controller's real pulse.
    private static async Task<RelayConfig> LearnSignature(string configPath)
    {
        Console.WriteLine("LEARN MODE: fire the controller now (press its start). " +
                          "Listening for 15 seconds...");
        var candidates = new ConcurrentDictionary<string, (ushort Company, byte[] Data, int Rssi)>();
        var watcher = new BluetoothLEAdvertisementWatcher
        {
            ScanningMode = BluetoothLEScanningMode.Active
        };
        watcher.Received += (_, e) =>
        {
            foreach (var md in e.Advertisement.ManufacturerData)
            {
                var data = md.Data.ToArray();
                var key = $"{md.CompanyId:X4}:{Convert.ToHexString(data)}";
                candidates[key] = (md.CompanyId, data, e.RawSignalStrengthInDBm);
            }
        };
        watcher.Start();
        await Task.Delay(TimeSpan.FromSeconds(15));
        watcher.Stop();

        if (candidates.IsEmpty)
        {
            Console.WriteLine("No manufacturer-data advertisements seen. If the " +
                              "controller pairs/connects instead of broadcasting, " +
                              "it lives in the GATT world and this relay shape " +
                              "does not fit it — the scan results will show that.");
            Environment.Exit(3);
        }

        var list = candidates.Values.ToList();
        for (int i = 0; i < list.Count; i++)
            Console.WriteLine($"  [{i}] company=0x{list[i].Company:X4} " +
                              $"payload={Convert.ToHexString(list[i].Data)} " +
                              $"(last seen {list[i].Rssi} dBm)");
        Console.Write("Pick the signature to relay: ");
        int pick = int.Parse(Console.ReadLine() ?? "0");
        var chosen = list[pick];

        // Relay the full payload we captured.
        var config = new RelayConfig
        {
            CompanyId = chosen.Company,
            PayloadHexPrefix = Convert.ToHexString(chosen.Data)
        };
        await File.WriteAllTextAsync(configPath,
            JsonSerializer.Serialize(config, new JsonSerializerOptions { WriteIndented = true }));
        Console.WriteLine($"Saved signature to {configPath}.");
        return config;
    }

    // ---------------------------------------------------------------- misc

    private static string FormatAddress(ulong address)
    {
        var bytes = BitConverter.GetBytes(address).Take(6).Reverse().ToArray();
        return string.Join(":", bytes.Select(b => b.ToString("X2")));
    }

    private static Dictionary<string, string> ParseOptions(string[] args)
    {
        var opts = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (int i = 0; i < args.Length; i++)
        {
            if (args[i].StartsWith("--"))
            {
                var key = args[i][2..];
                if (i + 1 < args.Length && !args[i + 1].StartsWith("--"))
                    opts[key] = args[++i];
                else
                    opts[key] = "true";
            }
        }
        return opts;
    }

    private static int OptInt(Dictionary<string, string> opts, string key, int fallback)
        => opts.TryGetValue(key, out var v) && int.TryParse(v, out var n) ? n : fallback;

    private static byte OptByte(Dictionary<string, string> opts, string key, byte fallback)
    {
        if (!opts.TryGetValue(key, out var v)) return fallback;
        if (v.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            return Convert.ToByte(v[2..], 16);
        return byte.TryParse(v, out var b) ? b : fallback;
    }

    private static async Task<int> RunMenu()
    {
        while (true)
        {
            Console.Clear();
            Console.WriteLine("PulseRelay");
            Console.WriteLine();
            Console.WriteLine("  1. Scan   — see Bluetooth devices and signal strength");
            Console.WriteLine("  2. Pulse  — broadcast a one-way command");
            Console.WriteLine("  3. Relay  — re-shout a controller's pulse (learns it first if needed)");
            Console.WriteLine("  4. Quit");
            Console.WriteLine();
            Console.Write("Pick a number: ");
            var pick = Console.ReadLine()?.Trim();

            try
            {
                switch (pick)
                {
                    case "1":
                        Console.WriteLine("Scanning for 2 minutes (Ctrl+C stops sooner).");
                        await Task.Delay(1500);
                        await RunScan(new Dictionary<string, string>
                        {
                            ["seconds"] = "120"
                        });
                        break;
                    case "2":
                        await RunPulse(new Dictionary<string, string>());
                        break;
                    case "3":
                        var configPath = "relay.json";
                        if (!File.Exists(configPath))
                        {
                            Console.WriteLine("No saved signature yet — learning it first.");
                            await LearnSignature(configPath);
                        }
                        await RunRelay(new Dictionary<string, string>());
                        break;
                    case "4":
                        return 0;
                    default:
                        continue;
                }
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"Error: {ex.Message}");
            }

            Console.WriteLine();
            Console.WriteLine("Press Enter to return to the menu.");
            Console.ReadLine();
        }
    }

    private static void PrintUsage()
    {
        Console.WriteLine("""
            PulseRelay — BLE scan + pulse relay

              scan   [--seconds N] [--log file.csv]   See devices + signal strength
              pulse  [--seconds N] [--command 0x01]   Broadcast a one-way pulse
              relay  [--learn] [--config relay.json]  Re-shout a heard pulse, loudly

            Typical gym-chair run:
              1. PulseRelay scan            (find the chairs/controller, watch RSSI)
              2. PulseRelay relay --learn   (fire the controller; save its signature)
              3. PulseRelay relay           (park it near the chairs and leave it)
            """);
    }
}
