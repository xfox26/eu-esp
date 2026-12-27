include std/unittest.e
include std/net/socket.e
include std/os.e

include ext/web/mdns.e

function encode_qname(sequence fqdn)
	sequence out = {}
	integer i = 1
	integer n = length(fqdn)
	while i <= n do
		integer dot = find('.', fqdn, i)
		integer seg_end = n
		if dot > 0 then seg_end = dot - 1 end if
		integer seg_len = seg_end - i + 1
		out = append(out, seg_len)
		out &= fqdn[i .. seg_end]
		i = seg_end + 2
	end while
	return append(out, 0)
end function

-- Send a DNS-SD PTR query with QU bit and return raw response bytes (or "")
function query_dnssd_ptr(sequence svc_fqdn, integer timeout_ms = 1000)
	object s = socket:create(socket:AF_INET, socket:SOCK_DGRAM, 0)
	if atom(s) then
		return ""
	end if
	socket:set_option(s, socket:SOL_SOCKET, socket:SO_REUSEADDR, 1)
	socket:bind(s, "0.0.0.0", 0)
	socket:set_multicast_ttl(s, 255)
	socket:set_multicast_loop(s, 1)

	-- Header: ID=0, Flags=0, QDCOUNT=1, AN=0, NS=0, AR=0; QTYPE=PTR(12), QCLASS=IN|QU(#8001)
	sequence pkt = {0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0} &
		encode_qname(svc_fqdn) &
		{0, 12, #80, #01}
	socket:send_to(s, pkt, "224.0.0.251", 5353, 0)

	atom deadline = time() + timeout_ms / 1000.0
	sequence reply = ""
	while time() < deadline do
		object sel = socket:select({s}, {}, {}, 0, 100000)
		if sequence(sel) and length(sel) >= 1 and sequence(sel[1]) and sel[1][socket:SELECT_IS_READABLE] then
			object rcv = socket:receive_from(s, 0)
			if sequence(rcv) and length(rcv) >= 3 and sequence(rcv[3]) and length(rcv[3]) >= 12 then
				if match("euweb-test", rcv[3]) > 0 then
					reply = rcv[3]
					exit
				end if
			end if
		end if
	end while
	socket:close(s)
	return reply
end function

-- ============================================================================
-- 1. Validation & Error Reporting
-- ============================================================================
test_equal("invalid empty hostname", 0, mdns_start(""))
test_true("last_error populated on invalid hostname", length(mdns_last_error()) > 0)
test_equal("invalid hyphen prefix hostname", 0, mdns_start("-bad"))
test_equal("invalid multi-label hostname", 0, mdns_start("foo.bar"))
test_equal("invalid ipv4 address", 0, mdns_start("okhost", "999.0.0.1"))
test_true("last_error populated on invalid ipv4", length(mdns_last_error()) > 0)

test_equal("invalid handle is_running", 0, mdns_is_running(99))
test_equal("invalid handle get_hostname", "", mdns_get_hostname(99))
test_equal("invalid handle get_ip", "", mdns_get_ip(99))
test_equal("invalid handle add_service", 0, mdns_add_service(99, "_http._tcp", 8080))
test_equal("invalid resolve hostname", "", mdns_resolve("bad host!", 200))

-- ============================================================================
-- 2. Live Responder Lifecycle (Auto-IP + Normalization + Service + Resolve)
-- ============================================================================
integer h1 = mdns_start("EuWeb-Test")
test_true("mdns_start returns positive handle", h1 > 0)
if h1 = 0 then
	printf(2, "ABORT: mdns_start failed: %s\n", {mdns_last_error()})
else
	test_equal("normalized hostname", "euweb-test.local", mdns_get_hostname(h1))
	test_true("auto-detected ip non-empty", length(mdns_get_ip(h1)) >= 7)
	test_equal("responder is running", 1, mdns_is_running(h1))

	test_equal("invalid service port rejected", 0, mdns_add_service(h1, "_http._tcp", 0))
	test_equal("invalid service type rejected", 0, mdns_add_service(h1, "http", 8080))
	test_equal("add _http._tcp service", 1, mdns_add_service(h1, "_http._tcp", 8080, {"path=/", "app=web-test"}))

	mdns_announce(h1)
	os:sleep(0.2)

	sequence resolved = mdns_resolve("EuWeb-Test.LOCAL", 1500)
	test_equal("resolve matches announced auto-ip", mdns_get_ip(h1), resolved)

	sequence dnssd_reply = query_dnssd_ptr("_http._tcp.local", 1500)
	test_true("dns-sd PTR reply received", length(dnssd_reply) >= 12)
	if length(dnssd_reply) >= 12 then
		test_equal("dns-sd reply QR=1 AA=1", #84, dnssd_reply[3])
		test_true("dns-sd reply contains instance label", match("euweb-test", dnssd_reply) > 0)
		test_true("dns-sd reply contains TXT record", match("path=/", dnssd_reply) > 0)
		test_true("dns-sd reply contains port 8080 (0x1F90)", match({#1F, #90}, dnssd_reply) > 0)
	end if

	mdns_stop(h1)
	test_equal("responder stopped after mdns_stop", 0, mdns_is_running(h1))
	mdns_stop(h1)  -- idempotent

	sequence after_stop = mdns_resolve("euweb-test", 400)
	test_equal("resolve returns empty after stop", "", after_stop)
end if

-- ============================================================================
-- 3. Explicit IPv4 & .local Suffix Handling
-- ============================================================================
integer h2 = mdns_start("web-custom-ip.local", "10.20.30.40", 60)
test_true("mdns_start explicit ip succeeds", h2 > 0)
if h2 > 0 then
	test_equal("explicit hostname normalized", "web-custom-ip.local", mdns_get_hostname(h2))
	test_equal("explicit ip preserved", "10.20.30.40", mdns_get_ip(h2))
	test_equal("resolve explicit ip", "10.20.30.40", mdns_resolve("web-custom-ip", 1500))
	mdns_stop(h2)
end if

-- ============================================================================
-- 4. Non-existent Host Timeout
-- ============================================================================
test_equal("resolve nonexistent times out cleanly", "", mdns_resolve("definitely-does-not-exist-98765", 300))

test_report()
