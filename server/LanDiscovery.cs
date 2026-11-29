using System.Buffers.Binary;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace SpatialPlayServer;

public sealed record LanInterfaceInfo(NetworkInterface Interface, IPAddress Ip, IPAddress Broadcast, int Score);

public static class LanDiscovery
{
    private const string MdnsMulticastIp = "224.0.0.251";
    private const int MdnsPort = 5353;
    private const string MdnsServiceType = "_tiktoklan._tcp.local.";
    private const int UdpDiscoverPort = 25252;

    private static readonly string[] VirtualHints =
    [
        "clash", "meta", "mihomo", "wintun", "tun", "tap", "utun",
        "wsl", "hyper-v", "vethernet", "vmware", "virtualbox", "vbox",
        "zerotier", "tailscale", "wireguard", "docker", "loopback", "bluetooth"
    ];

    public static List<LanInterfaceInfo> GetActiveLanInterfaces()
    {
        var result = new List<LanInterfaceInfo>();
        try
        {
            foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (ni.OperationalStatus != OperationalStatus.Up) continue;
                if (ni.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;

                var lowName = (ni.Name + " " + ni.Description).ToLowerInvariant();
                bool isVirt = VirtualHints.Any(h => lowName.Contains(h));

                var ipProps = ni.GetIPProperties();
                foreach (var ua in ipProps.UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    var b = ua.Address.GetAddressBytes();
                    if (b[0] == 127) continue;
                    if (b[0] == 169 && b[1] == 254) continue;
                    if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) continue;

                    int score = 10;
                    if (b[0] == 192 && b[1] == 168) score = 100;
                    else if (b[0] == 10) score = 80;
                    else if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) score = 70;
                    if (isVirt) score -= 60;

                    var bcast = IPAddress.Broadcast;
                    if (ua.IPv4Mask != null)
                    {
                        var m = ua.IPv4Mask.GetAddressBytes();
                        if (m.Length == 4)
                        {
                            bcast = new IPAddress([
                                (byte)(b[0] | ~m[0]),
                                (byte)(b[1] | ~m[1]),
                                (byte)(b[2] | ~m[2]),
                                (byte)(b[3] | ~m[3])
                            ]);
                        }
                    }

                    result.Add(new LanInterfaceInfo(ni, ua.Address, bcast, score));
                }
            }
        }
        catch { }
        return result;
    }

    public static string GetPrimaryLanIp()
    {
        var best = GetActiveLanInterfaces().OrderByDescending(x => x.Score).FirstOrDefault();
        return best?.Ip.ToString() ?? "127.0.0.1";
    }

    public static void Start(int httpPort, string appVersion, CancellationToken ct)
    {
        _ = Task.Run(() => RunUdpBroadcastLoop(httpPort, appVersion, ct), ct);
        _ = Task.Run(() => RunUdpProbeResponder(httpPort, appVersion, ct), ct);
        _ = Task.Run(() => RunMdnsAnnouncer(httpPort, appVersion, ct), ct);
        _ = Task.Run(() => RunMdnsResponder(httpPort, appVersion, ct), ct);
    }

    private static byte[] BuildBeaconPayload(string ip, int httpPort, string appVersion)
    {
        var host = Environment.MachineName;
        if (string.IsNullOrWhiteSpace(host)) host = "SpatialPlay-PC";
        return JsonSerializer.SerializeToUtf8Bytes(new
        {
            app = "TikTokLAN",
            name = host,
            ip,
            port = httpPort,
            version = appVersion
        });
    }

    private static async Task RunUdpBroadcastLoop(int httpPort, string appVersion, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                foreach (var info in GetActiveLanInterfaces().Where(x => x.Score > 0))
                {
                    var payload = BuildBeaconPayload(info.Ip.ToString(), httpPort, appVersion);
                    using var udp = new UdpClient(new IPEndPoint(info.Ip, 0));
                    udp.EnableBroadcast = true;
                    try { await udp.SendAsync(payload, new IPEndPoint(info.Broadcast, UdpDiscoverPort), ct); } catch { }
                    try { await udp.SendAsync(payload, new IPEndPoint(IPAddress.Broadcast, UdpDiscoverPort), ct); } catch { }
                }
            }
            catch { }

            try { await Task.Delay(2500, ct); } catch { break; }
        }
    }

    private static async Task RunUdpProbeResponder(int httpPort, string appVersion, CancellationToken ct)
    {
        try
        {
            using var udp = new UdpClient();
            udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            udp.Client.Bind(new IPEndPoint(IPAddress.Any, UdpDiscoverPort));

            while (!ct.IsCancellationRequested)
            {
                var res = await udp.ReceiveAsync(ct);
                var text = Encoding.UTF8.GetString(res.Buffer);
                if (text.Contains("SPATIALPLAY_DISCOVER", StringComparison.OrdinalIgnoreCase))
                {
                    var replyIp = PickMatchingLanIp(res.RemoteEndPoint.Address);
                    var reply = BuildBeaconPayload(replyIp, httpPort, appVersion);
                    await udp.SendAsync(reply, res.RemoteEndPoint, ct);
                }
            }
        }
        catch { }
    }

    private static string PickMatchingLanIp(IPAddress peer)
    {
        var pb = peer.GetAddressBytes();
        if (pb.Length == 4)
        {
            foreach (var info in GetActiveLanInterfaces().Where(x => x.Score > 0))
            {
                var lb = info.Ip.GetAddressBytes();
                if (lb[0] == pb[0] && lb[1] == pb[1] && lb[2] == pb[2])
                    return info.Ip.ToString();
            }
        }
        return GetPrimaryLanIp();
    }

    private static async Task RunMdnsAnnouncer(int httpPort, string appVersion, CancellationToken ct)
    {
        var cleanHost = SanitizeDnsLabel(Environment.MachineName);
        var instanceName = cleanHost + "._tiktoklan._tcp.local.";
        var targetHost = cleanHost + ".local.";
        var dst = new IPEndPoint(IPAddress.Parse(MdnsMulticastIp), MdnsPort);

        while (!ct.IsCancellationRequested)
        {
            SendMdnsOnAllLan(dst, instanceName, targetHost, httpPort, appVersion);
            try { await Task.Delay(8000, ct); } catch { break; }
        }
    }

    private static async Task RunMdnsResponder(int httpPort, string appVersion, CancellationToken ct)
    {
        var cleanHost = SanitizeDnsLabel(Environment.MachineName);
        var instanceName = cleanHost + "._tiktoklan._tcp.local.";
        var targetHost = cleanHost + ".local.";
        var mcastIp = IPAddress.Parse(MdnsMulticastIp);
        var dst = new IPEndPoint(mcastIp, MdnsPort);

        try
        {
            using var udp = new UdpClient();
            udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            udp.Client.Bind(new IPEndPoint(IPAddress.Any, MdnsPort));
            foreach (var info in GetActiveLanInterfaces().Where(x => x.Score > 0))
            {
                try { udp.JoinMulticastGroup(mcastIp, info.Ip); } catch { }
            }
            try { udp.JoinMulticastGroup(mcastIp); } catch { }

            while (!ct.IsCancellationRequested)
            {
                var res = await udp.ReceiveAsync(ct);
                if (res.Buffer.Length < 12) continue;
                ushort flags = BinaryPrimitives.ReadUInt16BigEndian(res.Buffer.AsSpan(2, 2));
                if ((flags & 0x8000) != 0) continue;
                var raw = Encoding.ASCII.GetString(res.Buffer).ToLowerInvariant();
                if (raw.Contains("_tiktoklan") || raw.Contains("_services"))
                {
                    SendMdnsOnAllLan(dst, instanceName, targetHost, httpPort, appVersion);
                }
            }
        }
        catch { }
    }

    private static void SendMdnsOnAllLan(IPEndPoint dst, string instanceName, string targetHost, int httpPort, string appVersion)
    {
        foreach (var info in GetActiveLanInterfaces().Where(x => x.Score > 0))
        {
            try
            {
                var pkt = BuildMdnsPacket(instanceName, targetHost, info.Ip.GetAddressBytes(), (ushort)httpPort, appVersion);
                using var udp = new UdpClient(new IPEndPoint(info.Ip, 0));
                udp.Send(pkt, pkt.Length, dst);
            }
            catch { }
        }
    }

    private static string SanitizeDnsLabel(string s)
    {
        var sb = new StringBuilder();
        foreach (char c in s)
        {
            if (char.IsAsciiLetterOrDigit(c) || c == '-') sb.Append(c);
            else if (c == ' ' || c == '_') sb.Append('-');
        }
        var res = sb.ToString().Trim('-');
        if (string.IsNullOrEmpty(res)) return "SpatialPlay-PC";
        return res.Length > 48 ? res[..48] : res;
    }

    private static byte[] EncodeDnsName(string name)
    {
        var list = new List<byte>();
        foreach (var part in name.TrimEnd('.').Split('.', StringSplitOptions.RemoveEmptyEntries))
        {
            var bytes = Encoding.UTF8.GetBytes(part.Length > 63 ? part[..63] : part);
            list.Add((byte)bytes.Length);
            list.AddRange(bytes);
        }
        list.Add(0);
        return list.ToArray();
    }

    private static void AppendRecord(List<byte> buf, string name, ushort rtype, ushort rclass, uint ttl, byte[] rdata)
    {
        buf.AddRange(EncodeDnsName(name));
        Span<byte> meta = stackalloc byte[10];
        BinaryPrimitives.WriteUInt16BigEndian(meta[0..2], rtype);
        BinaryPrimitives.WriteUInt16BigEndian(meta[2..4], rclass);
        BinaryPrimitives.WriteUInt32BigEndian(meta[4..8], ttl);
        BinaryPrimitives.WriteUInt16BigEndian(meta[8..10], (ushort)rdata.Length);
        buf.AddRange(meta.ToArray());
        buf.AddRange(rdata);
    }

    private static byte[] BuildMdnsPacket(string instanceName, string targetHost, byte[] ip4, ushort port, string appVersion)
    {
        var pkt = new List<byte>(256);
        var hdr = new byte[12];
        BinaryPrimitives.WriteUInt16BigEndian(hdr.AsSpan(2, 2), 0x8400);
        BinaryPrimitives.WriteUInt16BigEndian(hdr.AsSpan(6, 2), 4);
        pkt.AddRange(hdr);

        AppendRecord(pkt, MdnsServiceType, 12, 1, 120, EncodeDnsName(instanceName));

        var srv = new List<byte> { 0, 0, 0, 0, (byte)(port >> 8), (byte)(port & 0xFF) };
        srv.AddRange(EncodeDnsName(targetHost));
        AppendRecord(pkt, instanceName, 33, 0x8001, 120, srv.ToArray());

        var txt = new List<byte>();
        foreach (var item in new[] { "app=TikTokLAN", "ver=" + appVersion, "port=" + port })
        {
            var b = Encoding.UTF8.GetBytes(item);
            txt.Add((byte)b.Length);
            txt.AddRange(b);
        }
        AppendRecord(pkt, instanceName, 16, 0x8001, 120, txt.ToArray());
        AppendRecord(pkt, targetHost, 1, 0x8001, 120, ip4);
        return pkt.ToArray();
    }
}
