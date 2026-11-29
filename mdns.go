package main

import (
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

const (
	mdnsAddr        = "224.0.0.251:5353"
	mdnsServiceType = "_tiktoklan._tcp.local."
)

// startMDNSResponder broadcasts _tiktoklan._tcp.local. on the LAN so iOS NWBrowser
// can discover this Windows server automatically with zero external Go dependencies.
func startMDNSResponder(port int) {
	addr, err := net.ResolveUDPAddr("udp4", mdnsAddr)
	if err != nil {
		return
	}

	hostName, err := os.Hostname()
	if err != nil || strings.TrimSpace(hostName) == "" {
		hostName = "TikTokLAN-PC"
	}
	// Sanitize hostname for DNS label
	cleanHost := sanitizeDNSLabel(hostName)
	instanceName := cleanHost + "._tiktoklan._tcp.local."
	targetHost := cleanHost + ".local."

	// Periodic unsolicited announcements on every active IPv4 multicast interface
	go func() {
		ticker := time.NewTicker(15 * time.Second)
		defer ticker.Stop()

		sendMDNSAnnouncement(addr, instanceName, targetHost, port)
		for range ticker.C {
			sendMDNSAnnouncement(addr, instanceName, targetHost, port)
		}
	}()

	// Listen for incoming mDNS queries and answer when _tiktoklan._tcp.local. is queried
	conn, err := net.ListenMulticastUDP("udp4", nil, addr)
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
		// Only respond to queries (QR bit == 0)
		if flags&0x8000 != 0 {
			continue
		}
		if packetMentionsService(buf[:n]) {
			sendMDNSAnnouncement(addr, instanceName, targetHost, port)
		}
	}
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
		return "TikTokLAN-PC"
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

func sendMDNSAnnouncement(dst *net.UDPAddr, instanceName, targetHost string, port int) {
	ipStr := getPrimaryLANIP()
	ip := net.ParseIP(ipStr).To4()
	if ip == nil {
		return
	}

	pkt := buildMDNSResponsePacket(instanceName, targetHost, ip, uint16(port))
	conn, err := net.DialUDP("udp4", nil, dst)
	if err != nil {
		return
	}
	defer conn.Close()
	_, _ = conn.Write(pkt)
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
	// DNS Header: ID=0, Flags=0x8400 (Response + Authoritative), QD=0, AN=4, NS=0, AR=0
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

	// 1. PTR: _tiktoklan._tcp.local. -> <instanceName>
	pkt = appendDNSRecord(pkt, mdnsServiceType, typePTR, classIN, ttl, encodeDNSName(instanceName))

	// 2. SRV: <instanceName> -> priority=0, weight=0, port, targetHost
	srvData := make([]byte, 6)
	binary.BigEndian.PutUint16(srvData[4:6], port)
	srvData = append(srvData, encodeDNSName(targetHost)...)
	pkt = appendDNSRecord(pkt, instanceName, typeSRV, classIN|0x8000, ttl, srvData)

	// 3. TXT: version & path metadata
	txtItems := []string{
		"app=TikTokLAN",
		"ver=2.0",
		fmt.Sprintf("port=%d", port),
	}
	var txtData []byte
	for _, item := range txtItems {
		txtData = append(txtData, byte(len(item)))
		txtData = append(txtData, []byte(item)...)
	}
	pkt = appendDNSRecord(pkt, instanceName, typeTXT, classIN|0x8000, ttl, txtData)

	// 4. A: <targetHost> -> IPv4
	pkt = appendDNSRecord(pkt, targetHost, typeA, classIN|0x8000, ttl, ip4)

	return pkt
}
