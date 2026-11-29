package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

const (
	mdnsAddr        = "224.0.0.251:5353"
	mdnsServiceType = "_tiktoklan._tcp.local."
	udpDiscoverPort = 25252
)

type lanIfaceInfo struct {
	iface     net.Interface
	ip        net.IP
	broadcast net.IP
	score     int
}

func isVirtualInterfaceName(name string) bool {
	low := strings.ToLower(name)
	virtualHints := []string{
		"clash", "meta", "mihomo", "wintun", "tun", "tap", "utun",
		"wsl", "hyper-v", "vethernet", "vmware", "virtualbox", "vbox",
		"zerotier", "tailscale", "wireguard", "docker", "loopback", "bluetooth",
	}
	for _, h := range virtualHints {
		if strings.Contains(low, h) {
			return true
		}
	}
	return false
}

func getActiveLANInterfaces() []lanIfaceInfo {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var res []lanIfaceInfo
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		isVirt := isVirtualInterfaceName(iface.Name)
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			ipNet, ok := addr.(*net.IPNet)
			if !ok {
				continue
			}
			ip4 := ipNet.IP.To4()
			if ip4 == nil || ip4.IsLoopback() || ip4.IsLinkLocalUnicast() {
				continue
			}
			// Skip Clash fake-IP benchmark subnet 198.18.0.0/15
			if ip4[0] == 198 && (ip4[1] == 18 || ip4[1] == 19) {
				continue
			}

			score := 10
			if ip4[0] == 192 && ip4[1] == 168 {
				score = 100
			} else if ip4[0] == 10 {
				score = 80
			} else if ip4[0] == 172 && ip4[1] >= 16 && ip4[1] <= 31 {
				score = 70
			}
			if isVirt {
				score -= 60
			}

			mask := ipNet.Mask
			bcast := net.IPv4(255, 255, 255, 255)
			if len(mask) == 4 {
				bcast = net.IPv4(
					ip4[0]|^mask[0],
					ip4[1]|^mask[1],
					ip4[2]|^mask[2],
					ip4[3]|^mask[3],
				)
			}

			res = append(res, lanIfaceInfo{
				iface:     iface,
				ip:        ip4,
				broadcast: bcast,
				score:     score,
			})
		}
	}
	return res
}

// startMDNSResponder starts BOTH multi-interface Bonjour/mDNS (_tiktoklan._tcp.local.)
// AND direct UDP LAN broadcast discovery on port 25252 so iOS finds the server reliably
// even when Windows has Clash TUN or multiple virtual network adapters.
func startMDNSResponder(port int) {
	go startUDPBroadcastDiscovery(port)

	addr, err := net.ResolveUDPAddr("udp4", mdnsAddr)
	if err != nil {
		return
	}

	hostName, err := os.Hostname()
	if err != nil || strings.TrimSpace(hostName) == "" {
		hostName = "SpatialPlay-PC"
	}
	cleanHost := sanitizeDNSLabel(hostName)
	instanceName := cleanHost + "._tiktoklan._tcp.local."
	targetHost := cleanHost + ".local."

	// Periodic mDNS announcements sent explicitly out of each physical LAN interface
	go func() {
		ticker := time.NewTicker(8 * time.Second)
		defer ticker.Stop()

		sendMDNSOnAllLAN(addr, instanceName, targetHost, port)
		for range ticker.C {
			sendMDNSOnAllLAN(addr, instanceName, targetHost, port)
		}
	}()

	// Listen for mDNS queries on every physical LAN interface
	ifaces := getActiveLANInterfaces()
	for _, info := range ifaces {
		if info.score <= 0 {
			continue
		}
		go listenMDNSOnInterface(&info.iface, addr, instanceName, targetHost, port)
	}
	// Also listen on default interface as fallback
	go listenMDNSOnInterface(nil, addr, instanceName, targetHost, port)
}

func listenMDNSOnInterface(ifi *net.Interface, addr *net.UDPAddr, instanceName, targetHost string, port int) {
	conn, err := net.ListenMulticastUDP("udp4", ifi, addr)
	if err != nil {
		return
	}
	defer conn.Close()
	_ = conn.SetReadBuffer(65536)

	buf := make([]byte, 4096)
	for {
		n, _, err := conn.ReadFromUDP(buf)
		if err != nil || n < 12 {
			continue
		}
		flags := binary.BigEndian.Uint16(buf[2:4])
		if flags&0x8000 != 0 {
			continue
		}
		if packetMentionsService(buf[:n]) {
			sendMDNSOnAllLAN(addr, instanceName, targetHost, port)
		}
	}
}

func sendMDNSOnAllLAN(dst *net.UDPAddr, instanceName, targetHost string, port int) {
	ifaces := getActiveLANInterfaces()
	if len(ifaces) == 0 {
		return
	}
	for _, info := range ifaces {
		if info.score <= 0 {
			continue
		}
		pkt := buildMDNSResponsePacket(instanceName, targetHost, info.ip, uint16(port))
		laddr := &net.UDPAddr{IP: info.ip, Port: 0}
		conn, err := net.DialUDP("udp4", laddr, dst)
		if err != nil {
			continue
		}
		_, _ = conn.Write(pkt)
		_ = conn.Close()
	}
}

// startUDPBroadcastDiscovery handles direct UDP probe/reply AND periodic LAN beacons on port 25252.
func startUDPBroadcastDiscovery(httpPort int) {
	hostName, err := os.Hostname()
	if err != nil || strings.TrimSpace(hostName) == "" {
		hostName = "SpatialPlay-PC"
	}

	buildPayload := func(ipStr string) []byte {
		b, _ := json.Marshal(map[string]interface{}{
			"app":     "TikTokLAN",
			"name":    hostName,
			"ip":      ipStr,
			"port":    httpPort,
			"version": AppVersion,
		})
		return b
	}

	// 1. Periodic LAN UDP beacon every 2.5s to subnet broadcast & 255.255.255.255
	go func() {
		ticker := time.NewTicker(2500 * time.Millisecond)
		defer ticker.Stop()

		sendBeacons := func() {
			for _, info := range getActiveLANInterfaces() {
				if info.score <= 0 {
					continue
				}
				payload := buildPayload(info.ip.String())
				laddr := &net.UDPAddr{IP: info.ip, Port: 0}
				for _, targetIP := range []net.IP{info.broadcast, net.IPv4bcast} {
					dst := &net.UDPAddr{IP: targetIP, Port: udpDiscoverPort}
					if conn, err := net.DialUDP("udp4", laddr, dst); err == nil {
						_, _ = conn.Write(payload)
						_ = conn.Close()
					}
				}
			}
		}

		sendBeacons()
		for range ticker.C {
			sendBeacons()
		}
	}()

	// 2. Listen for active UDP discovery probes from iPhone
	listenAddr := &net.UDPAddr{IP: net.IPv4zero, Port: udpDiscoverPort}
	conn, err := net.ListenUDP("udp4", listenAddr)
	if err != nil {
		return
	}
	defer conn.Close()

	buf := make([]byte, 1024)
	for {
		n, remoteAddr, err := conn.ReadFromUDP(buf)
		if err != nil || n == 0 {
			continue
		}
		msg := strings.TrimSpace(string(buf[:n]))
		if strings.Contains(msg, "SPATIALPLAY_DISCOVER") {
			replyIP := pickMatchingLANIP(remoteAddr.IP)
			_, _ = conn.WriteToUDP(buildPayload(replyIP), remoteAddr)
		}
	}
}

func pickMatchingLANIP(peer net.IP) string {
	peer4 := peer.To4()
	if peer4 != nil {
		for _, info := range getActiveLANInterfaces() {
			if info.score > 0 && info.ip[0] == peer4[0] && info.ip[1] == peer4[1] && info.ip[2] == peer4[2] {
				return info.ip.String()
			}
		}
	}
	return getPrimaryLANIP()
}

func sanitizeDNSLabel(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' {
			b.WriteRune(r)
		} else if r == ' ' || r == '_' {
			b.WriteByte('-')
		}
	}
	res := strings.Trim(b.String(), "-")
	if res == "" {
		return "SpatialPlay-PC"
	}
	if len(res) > 48 {
		res = res[:48]
	}
	return res
}

func packetMentionsService(pkt []byte) bool {
	lower := strings.ToLower(string(pkt))
	return strings.Contains(lower, "_tiktoklan") || strings.Contains(lower, "_services")
}

func encodeDNSName(name string) []byte {
	var out []byte
	for _, part := range strings.Split(strings.TrimSuffix(name, "."), ".") {
		if part == "" {
			continue
		}
		if len(part) > 63 {
			part = part[:63]
		}
		out = append(out, byte(len(part)))
		out = append(out, []byte(part)...)
	}
	out = append(out, 0)
	return out
}

func appendDNSRecord(buf []byte, name string, rtype, rclass uint16, ttl uint32, rdata []byte) []byte {
	buf = append(buf, encodeDNSName(name)...)
	var meta [10]byte
	binary.BigEndian.PutUint16(meta[0:2], rtype)
	binary.BigEndian.PutUint16(meta[2:4], rclass)
	binary.BigEndian.PutUint32(meta[4:8], ttl)
	binary.BigEndian.PutUint16(meta[8:10], uint16(len(rdata)))
	buf = append(buf, meta[:]...)
	buf = append(buf, rdata...)
	return buf
}

func buildMDNSResponsePacket(instanceName, targetHost string, ip4 net.IP, port uint16) []byte {
	pkt := make([]byte, 12)
	binary.BigEndian.PutUint16(pkt[2:4], 0x8400)
	binary.BigEndian.PutUint16(pkt[6:8], 4)

	const (
		typeA   = 1
		typePTR = 12
		typeTXT = 16
		typeSRV = 33
		classIN = 1
		ttl     = 120
	)

	pkt = appendDNSRecord(pkt, mdnsServiceType, typePTR, classIN, ttl, encodeDNSName(instanceName))

	srvData := make([]byte, 6)
	binary.BigEndian.PutUint16(srvData[4:6], port)
	srvData = append(srvData, encodeDNSName(targetHost)...)
	pkt = appendDNSRecord(pkt, instanceName, typeSRV, classIN|0x8000, ttl, srvData)

	txtItems := []string{
		"app=TikTokLAN",
		"ver=" + AppVersion,
		fmt.Sprintf("port=%d", port),
	}
	var txtData []byte
	for _, item := range txtItems {
		txtData = append(txtData, byte(len(item)))
		txtData = append(txtData, []byte(item)...)
	}
	pkt = appendDNSRecord(pkt, instanceName, typeTXT, classIN|0x8000, ttl, txtData)
	pkt = appendDNSRecord(pkt, targetHost, typeA, classIN|0x8000, ttl, ip4)

	return pkt
}
