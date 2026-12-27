--**
-- Standalone mDNS (RFC 6762) and DNS-SD (RFC 6763) responder and resolver.
--
-- Pure Euphoria implementation built strictly on `std/net/socket.e` and
-- `std/thread.e`. Zero coupling with `ext/web/server.e`, `ext/web/http.e`,
-- or any other eu-web module.

namespace mdns

include std/net/socket.e
include std/thread.e
include std/text.e
include std/convert.e
include std/os.e
include std/io.e

constant
	MDNS_MCAST_ADDR = "224.0.0.251",
	MDNS_PORT       = 5353,
	DEFAULT_TTL     = 120,
	DEFAULT_TIMEOUT_MS = 2000,
	POLL_INTERVAL_USEC = 150000,   -- 150 ms select timeout for snappy stop/announce

	DNS_FLAG_RESPONSE_AA = #8400,  -- QR=1, AA=1
	DNS_TYPE_A   = 1,
	DNS_TYPE_PTR = 12,
	DNS_TYPE_TXT = 16,
	DNS_TYPE_SRV = 33,
	DNS_TYPE_ANY = 255,

	DNS_CLASS_IN       = 1,
	DNS_CLASS_IN_FLUSH = #8001,
	DNS_CLASS_QU_MASK  = #8000,
	DNS_CLASS_MASK     = #7FFF,

	DNSSD_ENUM_NAME = "_services._dns-sd._udp.local"

-- Responder record indices stored in g_responders
constant
	R_HOSTNAME    = 1,   -- normalized e.g. "myapp.local"
	R_LABEL       = 2,   -- first label e.g. "myapp"
	R_IP          = 3,   -- IPv4 string e.g. "192.168.1.42"
	R_IP_BYTES    = 4,   -- 4-byte sequence e.g. {192,168,1,42}
	R_TTL         = 5,   -- integer seconds
	R_STOP_SV     = 6,   -- shared_var (0 = run, 1 = stop)
	R_RUNNING_SV  = 7,   -- shared_var (0 = stopped, 1 = running)
	R_ANNOUNCE_SV = 8,   -- shared_var (1 = send immediate unsolicited announce)
	R_SERVICES_SV = 9,   -- shared_var holding list of {svc_type_fqdn, instance_fqdn, port, txt_records}
	R_SVC_MTX     = 10,  -- mutex protecting updates to R_SERVICES_SV
	R_TID         = 11   -- OS thread handle from thread_create()

-- Global registry (caller thread only)
sequence g_responders = {}
atom g_last_error_sv = shared_create("")
atom g_debug_sv = shared_create(0)

procedure mdns_log(sequence msg)
	if shared_get(g_debug_sv) then
		puts(1, "[mDNS] " & msg & "\n")
		io:flush(1)
	end if
end procedure

function qtype_name(integer qt)
	switch qt do
		case DNS_TYPE_A   then return "A"
		case DNS_TYPE_PTR then return "PTR"
		case DNS_TYPE_TXT then return "TXT"
		case DNS_TYPE_SRV then return "SRV"
		case DNS_TYPE_ANY then return "ANY"
		case else return sprintf("TYPE%d", qt)
	end switch
end function

-- ============================================================================
-- Error & Utility Helpers
-- ============================================================================

procedure set_error(sequence msg)
	shared_set(g_last_error_sv, msg)
end procedure

function valid_handle(integer handle)
	if handle < 1 or handle > length(g_responders) then
		return 0
	end if
	return sequence(g_responders[handle])
end function

function is_hostname_char(integer c)
	return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c = '-'
end function

-- Normalize hostname to lowercase "<label>.local" (returns {ok, fqdn, label}).
function normalize_hostname(sequence raw)
	sequence s = text:lower(text:trim(raw))
	while length(s) > 0 and s[$] = '.' do
		s = s[1 .. $ - 1]
	end while
	if length(s) = 0 then
		return {0, "", ""}
	end if
	if length(s) > 6 and equal(s[$ - 5 .. $], ".local") then
		s = s[1 .. $ - 6]
	end if
	while length(s) > 0 and s[$] = '.' do
		s = s[1 .. $ - 1]
	end while
	if length(s) = 0 or length(s) > 63 then
		return {0, "", ""}
	end if
	if s[1] = '-' or s[$] = '-' then
		return {0, "", ""}
	end if
	for i = 1 to length(s) do
		if not is_hostname_char(s[i]) then
			return {0, "", ""}
		end if
	end for
	return {1, s & ".local", s}
end function

-- Normalize DNS-SD service type to lowercase "<svc>.<proto>.local" (returns {ok, fqdn}).
function normalize_service_type(sequence raw)
	sequence s = text:lower(text:trim(raw))
	while length(s) > 0 and s[$] = '.' do
		s = s[1 .. $ - 1]
	end while
	if length(s) = 0 then
		return {0, ""}
	end if
	if length(s) > 6 and equal(s[$ - 5 .. $], ".local") then
		s = s[1 .. $ - 6]
	end if
	while length(s) > 0 and s[$] = '.' do
		s = s[1 .. $ - 1]
	end while
	if length(s) = 0 or find('.', s) = 0 then
		return {0, ""}
	end if
	if s[1] = '.' or s[$] = '.' then
		return {0, ""}
	end if
	return {1, s & ".local"}
end function

-- Parse dotted-quad IPv4 string -> {1, {a,b,c,d}} or {0, {}}.
function parse_ipv4(sequence s)
	sequence t = text:trim(s)
	if length(t) = 0 then
		return {0, {}}
	end if
	sequence octets = {}
	integer start_pos = 1
	for i = 1 to length(t) + 1 do
		if i > length(t) or t[i] = '.' then
			if i = start_pos then
				return {0, {}}
			end if
			sequence part = t[start_pos .. i - 1]
			if length(part) > 3 then
				return {0, {}}
			end if
			integer val = 0
			for k = 1 to length(part) do
				integer ch = part[k]
				if ch < '0' or ch > '9' then
					return {0, {}}
				end if
				val = val * 10 + (ch - '0')
			end for
			if val < 0 or val > 255 then
				return {0, {}}
			end if
			octets = append(octets, val)
			start_pos = i + 1
		end if
	end for
	if length(octets) != 4 then
		return {0, {}}
	end if
	return {1, octets}
end function

-- Auto-detect primary LAN IPv4 address using UDP connect + local_address().
-- Sends no packets onto the network; falls back to "127.0.0.1" when offline.
function detect_local_ipv4()
	object s = socket:create(socket:AF_INET, socket:SOCK_DGRAM, 0)
	if atom(s) then
		return "127.0.0.1"
	end if
	integer rc = socket:connect(s, "8.8.8.8", 53)
	sequence ip = "127.0.0.1"
	if rc = socket:OK then
		object la = socket:local_address(s)
		if sequence(la) and length(la) >= 1 and sequence(la[1]) then
			sequence cand = la[1]
			if length(cand) > 0 and not equal(cand, "0.0.0.0") then
				ip = cand
			end if
		end if
	end if
	socket:close(s)
	return ip
end function

-- ============================================================================
-- Binary DNS Wire Encoding / Decoding (never use sprintf("%s") with NUL bytes)
-- ============================================================================

function u16_be(integer v)
	return {
		and_bits(floor(v / 256), #FF),
		and_bits(v, #FF)
	}
end function

function u32_be(atom v)
	return {
		and_bits(floor(v / 16777216), #FF),
		and_bits(floor(v / 65536), #FF),
		and_bits(floor(v / 256), #FF),
		and_bits(v, #FF)
	}
end function

function read_u16_be(sequence data, integer pos)
	if pos < 1 or pos + 1 > length(data) then
		return -1
	end if
	return and_bits(data[pos], #FF) * 256 + and_bits(data[pos + 1], #FF)
end function

function encode_dns_name(sequence fqdn)
	sequence out = {}
	integer n = length(fqdn)
	integer i = 1
	while i <= n do
		if fqdn[i] = '.' then
			i += 1
			continue
		end if
		integer dot = find('.', fqdn, i)
		integer seg_end = n
		if dot > 0 then
			seg_end = dot - 1
		end if
		integer seg_len = seg_end - i + 1
		if seg_len > 63 then
			seg_len = 63
		end if
		out = append(out, seg_len)
		out &= fqdn[i .. i + seg_len - 1]
		i = seg_end + 2
	end while
	out = append(out, 0)
	return out
end function

-- Decode a DNS name supporting compression pointers (0xC0).
-- Returns {ok, lowercase_fqdn, next_pos}.
function decode_dns_name(sequence data, integer offset)
	integer n = length(data)
	integer pos = offset
	integer next_pos = 0
	integer jumped = 0
	integer jumps = 0
	sequence labels = {}

	while pos >= 1 and pos <= n do
		integer b = and_bits(data[pos], #FF)
		if b = 0 then
			if not jumped then
				next_pos = pos + 1
			end if
			sequence fqdn = ""
			for i = 1 to length(labels) do
				if i > 1 then
					fqdn = append(fqdn, '.')
				end if
				fqdn &= labels[i]
			end for
			return {1, text:lower(fqdn), next_pos}
		elsif and_bits(b, #C0) = #C0 then
			if pos + 1 > n then
				return {0, "", 0}
			end if
			integer ptr = and_bits(b, #3F) * 256 + and_bits(data[pos + 1], #FF)
			if not jumped then
				next_pos = pos + 2
				jumped = 1
			end if
			jumps += 1
			if jumps > 64 then
				return {0, "", 0}
			end if
			pos = ptr + 1
		elsif and_bits(b, #C0) != 0 then
			return {0, "", 0}
		else
			if pos + b > n then
				return {0, "", 0}
			end if
			labels = append(labels, data[pos + 1 .. pos + b])
			pos += b + 1
		end if
	end while

	return {0, "", 0}
end function

function encode_rr(sequence owner, integer rtype, integer rclass, atom ttl, sequence rdata)
	return encode_dns_name(owner) &
		u16_be(rtype) &
		u16_be(rclass) &
		u32_be(ttl) &
		u16_be(length(rdata)) &
		rdata
end function

function encode_txt_rdata(sequence txt_records)
	if length(txt_records) = 0 then
		return {0}
	end if
	sequence out = {}
	for i = 1 to length(txt_records) do
		sequence txt_item = txt_records[i]
		integer elen = length(txt_item)
		if elen > 255 then
			elen = 255
			txt_item = txt_item[1 .. 255]
		end if
		out = append(out, elen)
		out &= txt_item
	end for
	return out
end function

function build_a_rr(sequence hostname, sequence ip_bytes, atom ttl)
	return encode_rr(hostname, DNS_TYPE_A, DNS_CLASS_IN_FLUSH, ttl, ip_bytes)
end function

function build_ptr_rr(sequence owner, sequence target, atom ttl)
	return encode_rr(owner, DNS_TYPE_PTR, DNS_CLASS_IN, ttl, encode_dns_name(target))
end function

function build_srv_rr(sequence instance_fqdn, integer port, sequence target_host, atom ttl)
	sequence rdata = u16_be(0) & u16_be(0) & u16_be(port) & encode_dns_name(target_host)
	return encode_rr(instance_fqdn, DNS_TYPE_SRV, DNS_CLASS_IN_FLUSH, ttl, rdata)
end function

function build_txt_rr(sequence instance_fqdn, sequence txt_records, atom ttl)
	return encode_rr(instance_fqdn, DNS_TYPE_TXT, DNS_CLASS_IN_FLUSH, ttl, encode_txt_rdata(txt_records))
end function

function build_dns_header(integer flags, integer qdcount, integer ancount, integer arcount)
	return u16_be(0) & u16_be(flags) & u16_be(qdcount) & u16_be(ancount) & u16_be(0) & u16_be(arcount)
end function

function build_query_packet(sequence fqdn, integer qtype, integer qu_flag = 0)
	integer qclass = DNS_CLASS_IN
	if qu_flag then
		qclass = or_bits(DNS_CLASS_IN, DNS_CLASS_QU_MASK)
	end if
	return build_dns_header(0, 1, 0, 0) &
		encode_dns_name(fqdn) &
		u16_be(qtype) &
		u16_be(qclass)
end function

function build_full_announcement(sequence hostname, sequence ip_bytes, sequence services, atom ttl)
	sequence answers = build_a_rr(hostname, ip_bytes, ttl)
	integer ancount = 1

	for i = 1 to length(services) do
		sequence svc = services[i]
		sequence svc_type = svc[1]
		sequence instance_fqdn = svc[2]
		integer port = svc[3]
		sequence txts = svc[4]

		answers &= build_ptr_rr(DNSSD_ENUM_NAME, svc_type, ttl)
		answers &= build_ptr_rr(svc_type, instance_fqdn, ttl)
		answers &= build_srv_rr(instance_fqdn, port, hostname, ttl)
		answers &= build_txt_rr(instance_fqdn, txts, ttl)
		ancount += 4
	end for

	return build_dns_header(DNS_FLAG_RESPONSE_AA, 0, ancount, 0) & answers
end function

-- Build response packets for an incoming mDNS query.
-- Returns {has_reply, reply_bytes, want_unicast, summary}.
function build_query_response(sequence pkt, sequence hostname, sequence ip_bytes, sequence services, atom ttl)
	if length(pkt) < 12 then
		return {0, {}, 0, ""}
	end if
	integer flags = read_u16_be(pkt, 3)
	-- Ignore response packets (QR=1)
	if flags < 0 or and_bits(flags, #8000) != 0 then
		return {0, {}, 0, ""}
	end if
	integer qdcount = read_u16_be(pkt, 5)
	if qdcount <= 0 then
		return {0, {}, 0, ""}
	end if

	integer pos = 13
	sequence answers = {}
	sequence additionals = {}
	sequence summary = ""
	integer ancount = 0
	integer arcount = 0
	integer want_unicast = 0
	integer sent_a = 0

	for q = 1 to qdcount do
		sequence dec = decode_dns_name(pkt, pos)
		if dec[1] = 0 then
			exit
		end if
		sequence qname = dec[2]
		pos = dec[3]
		if pos + 3 > length(pkt) then
			exit
		end if
		integer qtype = read_u16_be(pkt, pos)
		integer qclass_raw = read_u16_be(pkt, pos + 2)
		pos += 4

		integer is_qu = (and_bits(qclass_raw, DNS_CLASS_QU_MASK) != 0)
		if is_qu then
			want_unicast = 1
		end if
		integer qclass = and_bits(qclass_raw, DNS_CLASS_MASK)
		if qclass != DNS_CLASS_IN and qclass != DNS_TYPE_ANY then
			continue
		end if

		if length(summary) > 0 then
			summary &= ", "
		end if
		sequence qu_tag = ""
		if is_qu then
			qu_tag = " (QU)"
		end if
		summary &= sprintf("%s %s%s", {qname, qtype_name(qtype), qu_tag})

		-- 1. Query for our host A / ANY record
		if equal(qname, hostname) and (qtype = DNS_TYPE_A or qtype = DNS_TYPE_ANY) then
			if not sent_a then
				answers &= build_a_rr(hostname, ip_bytes, ttl)
				ancount += 1
				sent_a = 1
			end if
		end if

		-- 2. DNS-SD meta-enumeration query
		if equal(qname, DNSSD_ENUM_NAME) and (qtype = DNS_TYPE_PTR or qtype = DNS_TYPE_ANY) then
			for i = 1 to length(services) do
				answers &= build_ptr_rr(DNSSD_ENUM_NAME, services[i][1], ttl)
				ancount += 1
			end for
		end if

		-- 3. Service type PTR/ANY and instance SRV/TXT/ANY queries
		for i = 1 to length(services) do
			sequence svc = services[i]
			sequence svc_type = svc[1]
			sequence instance_fqdn = svc[2]
			integer port = svc[3]
			sequence txts = svc[4]

			if equal(qname, svc_type) and (qtype = DNS_TYPE_PTR or qtype = DNS_TYPE_ANY) then
				answers &= build_ptr_rr(svc_type, instance_fqdn, ttl)
				ancount += 1
				additionals &= build_srv_rr(instance_fqdn, port, hostname, ttl)
				additionals &= build_txt_rr(instance_fqdn, txts, ttl)
				arcount += 2
				if not sent_a then
					additionals &= build_a_rr(hostname, ip_bytes, ttl)
					arcount += 1
					sent_a = 1
				end if
			elsif equal(qname, instance_fqdn) then
				if qtype = DNS_TYPE_SRV or qtype = DNS_TYPE_ANY then
					answers &= build_srv_rr(instance_fqdn, port, hostname, ttl)
					ancount += 1
					if not sent_a then
						additionals &= build_a_rr(hostname, ip_bytes, ttl)
						arcount += 1
						sent_a = 1
					end if
				end if
				if qtype = DNS_TYPE_TXT or qtype = DNS_TYPE_ANY then
					answers &= build_txt_rr(instance_fqdn, txts, ttl)
					ancount += 1
				end if
			end if
		end for
	end for

	if ancount = 0 then
		return {0, {}, 0, summary}
	end if

	sequence reply = build_dns_header(DNS_FLAG_RESPONSE_AA, 0, ancount, arcount) & answers & additionals
	return {1, reply, want_unicast, summary}
end function

-- Parse an A record matching `target_fqdn` from a DNS response packet.
-- Returns IPv4 string or "" if not found.
function parse_a_response(sequence pkt, sequence target_fqdn)
	if length(pkt) < 12 then
		return ""
	end if
	integer flags = read_u16_be(pkt, 3)
	-- Must be a response (QR=1)
	if flags < 0 or and_bits(flags, #8000) = 0 then
		return ""
	end if
	integer qdcount = read_u16_be(pkt, 5)
	integer ancount = read_u16_be(pkt, 7)
	integer nscount = read_u16_be(pkt, 9)
	integer arcount = read_u16_be(pkt, 11)
	integer pos = 13

	-- Skip questions
	for q = 1 to qdcount do
		sequence dec = decode_dns_name(pkt, pos)
		if dec[1] = 0 then
			return ""
		end if
		pos = dec[3] + 4
		if pos > length(pkt) + 1 then
			return ""
		end if
	end for

	integer total_rr = ancount + nscount + arcount
	for i = 1 to total_rr do
		sequence dec = decode_dns_name(pkt, pos)
		if dec[1] = 0 then
			exit
		end if
		sequence rname = dec[2]
		pos = dec[3]
		if pos + 9 > length(pkt) then
			exit
		end if
		integer rtype = read_u16_be(pkt, pos)
		integer rdlength = read_u16_be(pkt, pos + 8)
		integer rdata_pos = pos + 10
		if rdata_pos + rdlength - 1 > length(pkt) then
			exit
		end if
		-- Ignore goodbye records (TTL = 0)
		atom rttl = and_bits(pkt[pos + 4], #FF) * 16777216 +
					and_bits(pkt[pos + 5], #FF) * 65536 +
					and_bits(pkt[pos + 6], #FF) * 256 +
					and_bits(pkt[pos + 7], #FF)
		if rtype = DNS_TYPE_A and rdlength = 4 and rttl > 0 and equal(rname, target_fqdn) then
			return sprintf("%d.%d.%d.%d", {
				and_bits(pkt[rdata_pos], #FF),
				and_bits(pkt[rdata_pos + 1], #FF),
				and_bits(pkt[rdata_pos + 2], #FF),
				and_bits(pkt[rdata_pos + 3], #FF)
			})
		end if
		pos = rdata_pos + rdlength
	end for

	return ""
end function

-- ============================================================================
-- Socket Setup & Responder Thread
-- ============================================================================

function open_mdns_socket(integer bind_port, integer join_group)
	object s = socket:create(socket:AF_INET, socket:SOCK_DGRAM, 0)
	if atom(s) then
		return {0, sprintf("socket:create failed (err=%d)", s)}
	end if

	socket:set_option(s, socket:SOL_SOCKET, socket:SO_REUSEADDR, 1)
	if socket:SO_REUSEPORT != socket:ESOCK_UNDEFINED_VALUE then
		socket:set_option(s, socket:SOL_SOCKET, socket:SO_REUSEPORT, 1)
	end if

	integer rc = socket:bind(s, "0.0.0.0", bind_port)
	if rc != socket:OK then
		socket:close(s)
		return {0, sprintf("socket:bind(0.0.0.0:%d) failed (err=%d)", {bind_port, rc})}
	end if

	socket:set_multicast_ttl(s, 255)
	socket:set_multicast_loop(s, 1)

	if join_group then
		rc = socket:join_multicast_group(s, MDNS_MCAST_ADDR, "0.0.0.0")
		if rc != socket:OK then
			socket:close(s)
			return {0, sprintf("socket:join_multicast_group(%s) failed (err=%d)", {MDNS_MCAST_ADDR, rc})}
		end if
	end if

	return {1, s}
end function

procedure responder_thread(sequence hostname, sequence ip_bytes, integer ttl,
		atom stop_sv, atom running_sv, atom announce_sv, atom services_sv,
		atom init_status_sv, atom init_err_sv)

	-- Create and own the UDP multicast socket strictly inside this thread
	-- so its delete_routine pointer is never duplicated across thread_create().
	sequence sock_res = open_mdns_socket(MDNS_PORT, 1)
	if sock_res[1] = 0 then
		shared_set(init_err_sv, sock_res[2])
		shared_set(init_status_sv, -1)
		return
	end if
	socket:socket sock = sock_res[2]

	shared_set(running_sv, 1)
	shared_set(init_status_sv, 1)

	-- Initial unsolicited multicast announcement
	sequence init_services = shared_get(services_sv)
	sequence init_pkt = build_full_announcement(hostname, ip_bytes, init_services, ttl)
	socket:send_to(sock, init_pkt, MDNS_MCAST_ADDR, MDNS_PORT, 0)
	mdns_log(sprintf("announce (initial) -> %s:%d %s (ttl=%d, services=%d, %d bytes)", {
		MDNS_MCAST_ADDR, MDNS_PORT, hostname, ttl, length(init_services), length(init_pkt)
	}))

	while not shared_get(stop_sv) do
		if shared_get(announce_sv) then
			shared_set(announce_sv, 0)
			sequence svcs = shared_get(services_sv)
			sequence pkt = build_full_announcement(hostname, ip_bytes, svcs, ttl)
			socket:send_to(sock, pkt, MDNS_MCAST_ADDR, MDNS_PORT, 0)
			mdns_log(sprintf("announce -> %s:%d %s (ttl=%d, services=%d, %d bytes)", {
				MDNS_MCAST_ADDR, MDNS_PORT, hostname, ttl, length(svcs), length(pkt)
			}))
		end if

		object sel = socket:select({sock}, {}, {}, 0, POLL_INTERVAL_USEC)
		if sequence(sel) and length(sel) >= 1 and sequence(sel[1]) and sel[1][socket:SELECT_IS_READABLE] then
			object rcv = socket:receive_from(sock, 0)
			if sequence(rcv) and length(rcv) >= 3 and sequence(rcv[3]) and length(rcv[3]) >= 12 then
				sequence peer_ip = rcv[1]
				integer peer_port = rcv[2]
				sequence data = rcv[3]
				sequence svcs = shared_get(services_sv)
				sequence resp = build_query_response(data, hostname, ip_bytes, svcs, ttl)
				if resp[1] = 1 then
					sequence reply = resp[2]
					integer want_unicast = resp[3]
					sequence qsum = resp[4]
					mdns_log(sprintf("query match from %s:%d -> [%s]", {peer_ip, peer_port, qsum}))
					-- Legacy unicast queries (source port != 5353) or QU bit reply directly to sender
					if want_unicast or peer_port != MDNS_PORT then
						socket:send_to(sock, reply, peer_ip, peer_port, 0)
						mdns_log(sprintf("reply (unicast) -> %s:%d (%d bytes)", {peer_ip, peer_port, length(reply)}))
					end if
					if peer_port = MDNS_PORT or not want_unicast then
						socket:send_to(sock, reply, MDNS_MCAST_ADDR, MDNS_PORT, 0)
						mdns_log(sprintf("reply (multicast) -> %s:%d (%d bytes)", {MDNS_MCAST_ADDR, MDNS_PORT, length(reply)}))
					end if
				elsif length(resp[4]) > 0 then
					mdns_log(sprintf("query ignored from %s:%d -> [%s]", {peer_ip, peer_port, resp[4]}))
				end if
			end if
		end if
	end while

	-- Send goodbye packet (TTL = 0) before shutting down
	sequence final_svcs = shared_get(services_sv)
	sequence bye_pkt = build_full_announcement(hostname, ip_bytes, final_svcs, 0)
	socket:send_to(sock, bye_pkt, MDNS_MCAST_ADDR, MDNS_PORT, 0)
	mdns_log(sprintf("goodbye -> %s:%d %s (ttl=0, services=%d, %d bytes)", {
		MDNS_MCAST_ADDR, MDNS_PORT, hostname, length(final_svcs), length(bye_pkt)
	}))

	socket:leave_multicast_group(sock, MDNS_MCAST_ADDR, "0.0.0.0")
	socket:close(sock)
	shared_set(running_sv, 0)
	mdns_log("stopped responder for " & hostname)
end procedure

-- ============================================================================
-- Public API
-- ============================================================================

--**
-- Start a dedicated mDNS responder thread for `<hostname>.local`.
--
-- Parameters:
--   * `hostname` - host label or FQDN (e.g. `"myapp"` or `"myapp.local"`), normalized to lowercase + `.local`
--   * `ip`       - optional IPv4 address (`""` auto-detects the primary LAN interface)
--   * `ttl`      - record TTL in seconds (default `120`)
--
-- Returns:
--   Positive integer handle on success, or `0` on failure (check `mdns_last_error()`).
public function mdns_start(sequence hostname, sequence ip = "", integer ttl = DEFAULT_TTL)
	set_error("")

	sequence nh = normalize_hostname(hostname)
	if nh[1] = 0 then
		set_error("invalid mDNS hostname: " & hostname)
		return 0
	end if
	sequence fqdn = nh[2]
	sequence host_label = nh[3]

	sequence resolved_ip = text:trim(ip)
	if length(resolved_ip) = 0 then
		resolved_ip = detect_local_ipv4()
	end if
	sequence ip_parsed = parse_ipv4(resolved_ip)
	if ip_parsed[1] = 0 then
		set_error("invalid IPv4 address: " & resolved_ip)
		return 0
	end if
	sequence ip_bytes = ip_parsed[2]

	integer use_ttl = ttl
	if use_ttl <= 0 then
		use_ttl = DEFAULT_TTL
	end if

	atom stop_sv = shared_create(0)
	atom running_sv = shared_create(0)
	atom announce_sv = shared_create(0)
	atom services_sv = shared_create({})
	atom init_status_sv = shared_create(0)
	atom init_err_sv = shared_create("")
	atom svc_mtx = mutex_create()

	atom tid = thread_create(routine_id("responder_thread"), {
		fqdn, ip_bytes, use_ttl, stop_sv, running_sv, announce_sv, services_sv,
		init_status_sv, init_err_sv
	}, 1)
	if tid = 0 then
		set_error("failed to create mDNS responder thread")
		return 0
	end if

	-- Wait for responder thread to bind socket and join multicast group
	integer waited = 0
	while shared_get(init_status_sv) = 0 and waited < 100 do
		os:sleep(0.01)
		waited += 1
	end while

	integer status = shared_get(init_status_sv)
	if status != 1 then
		shared_set(stop_sv, 1)
		thread_join(tid)
		sequence err_msg = shared_get(init_err_sv)
		if length(err_msg) = 0 then
			err_msg = "mDNS responder thread failed to start"
		end if
		set_error(err_msg)
		return 0
	end if

	g_responders = append(g_responders, {
		fqdn, host_label, resolved_ip, ip_bytes, use_ttl,
		stop_sv, running_sv, announce_sv, services_sv, svc_mtx, tid
	})
	mdns_log(sprintf("started responder for %s -> %s (ttl=%d, handle=%d)", {
		fqdn, resolved_ip, use_ttl, length(g_responders)
	}))
	return length(g_responders)
end function

--**
-- Register a DNS-SD service on an active mDNS responder and trigger an announcement.
--
-- Example: `mdns_add_service(h, "_http._tcp", 8080, {"path=/"})`
-- Returns `1` on success, `0` on failure (check `mdns_last_error()`).
public function mdns_add_service(integer handle, sequence service_type, integer port, sequence txt_records = {})
	set_error("")
	if not valid_handle(handle) then
		set_error("invalid mDNS handle")
		return 0
	end if
	if port < 1 or port > 65535 then
		set_error("invalid service port")
		return 0
	end if
	sequence ns = normalize_service_type(service_type)
	if ns[1] = 0 then
		set_error("invalid DNS-SD service type: " & service_type)
		return 0
	end if

	sequence r = g_responders[handle]
	sequence svc_fqdn = ns[2]
	sequence instance_fqdn = r[R_LABEL] & "." & svc_fqdn

	mutex_lock(r[R_SVC_MTX])
	sequence svcs = shared_get(r[R_SERVICES_SV])
	svcs = append(svcs, {svc_fqdn, instance_fqdn, port, txt_records})
	shared_set(r[R_SERVICES_SV], svcs)
	mutex_unlock(r[R_SVC_MTX])

	shared_set(r[R_ANNOUNCE_SV], 1)
	mdns_log(sprintf("add_service %s (instance=%s, port=%d, txt_count=%d)", {
		svc_fqdn, instance_fqdn, port, length(txt_records)
	}))
	return 1
end function

--**
-- Trigger an immediate unsolicited multicast announcement (useful after network change or wake).
public procedure mdns_announce(integer handle)
	if not valid_handle(handle) then
		return
	end if
	shared_set(g_responders[handle][R_ANNOUNCE_SV], 1)
end procedure

--**
-- Return the normalized hostname (e.g. `"myapp.local"`), or `""` for an invalid handle.
public function mdns_get_hostname(integer handle)
	if not valid_handle(handle) then
		return ""
	end if
	return g_responders[handle][R_HOSTNAME]
end function

--**
-- Return the announced IPv4 address (e.g. `"192.168.1.42"`), or `""` for an invalid handle.
public function mdns_get_ip(integer handle)
	if not valid_handle(handle) then
		return ""
	end if
	return g_responders[handle][R_IP]
end function

--**
-- Return `1` if the responder thread is currently running, `0` otherwise.
public function mdns_is_running(integer handle)
	if not valid_handle(handle) then
		return 0
	end if
	return shared_get(g_responders[handle][R_RUNNING_SV])
end function

--**
-- Enable (`1`) or disable (`0`) verbose `[mDNS]` debug logging to stdout.
public procedure mdns_set_debug(integer enabled)
	shared_set(g_debug_sv, enabled != 0)
end procedure

--**
-- Return the last error message recorded by `mdns`.
public function mdns_last_error()
	return shared_get(g_last_error_sv)
end function

--**
-- Send a goodbye packet (`TTL = 0`), stop the responder thread cleanly, and close its UDP socket.
public procedure mdns_stop(integer handle)
	if not valid_handle(handle) then
		return
	end if
	sequence r = g_responders[handle]
	shared_set(r[R_STOP_SV], 1)
	if r[R_TID] != 0 then
		thread_join(r[R_TID])
		r[R_TID] = 0
	end if
	shared_set(r[R_RUNNING_SV], 0)
	g_responders[handle] = 0
end procedure

--**
-- Resolve `<hostname>.local` via mDNS (`224.0.0.251:5353`).
-- Returns the IPv4 address string on success, or `""` on timeout/error.
public function mdns_resolve(sequence hostname, integer timeout_ms = DEFAULT_TIMEOUT_MS)
	set_error("")
	sequence nh = normalize_hostname(hostname)
	if nh[1] = 0 then
		set_error("invalid mDNS hostname: " & hostname)
		return ""
	end if
	sequence fqdn = nh[2]

	integer total_ms = timeout_ms
	if total_ms <= 0 then
		total_ms = DEFAULT_TIMEOUT_MS
	end if

	-- Use an ephemeral UDP socket with QU bit so responders reply directly via unicast
	-- even when port 5353 is already bound by a local mDNS daemon.
	sequence sock_res = open_mdns_socket(0, 0)
	if sock_res[1] = 0 then
		set_error(sock_res[2])
		return ""
	end if
	socket:socket sock = sock_res[2]

	sequence query = build_query_packet(fqdn, DNS_TYPE_A, 1)
	integer sent = socket:send_to(sock, query, MDNS_MCAST_ADDR, MDNS_PORT, 0)
	if sent < 0 then
		socket:close(sock)
		set_error(sprintf("socket:send_to failed (err=%d)", sent))
		return ""
	end if
	mdns_log(sprintf("resolve query -> %s:%d %s A (QU, timeout=%dms)", {
		MDNS_MCAST_ADDR, MDNS_PORT, fqdn, total_ms
	}))

	atom start_t = time()
	atom deadline = start_t + total_ms / 1000.0
	atom next_retry = start_t + 0.5
	sequence result = ""

	while time() < deadline do
		atom rem = deadline - time()
		if rem <= 0 then
			exit
		end if
		integer wait_usec = floor(rem * 1000000)
		if wait_usec > 100000 then
			wait_usec = 100000
		elsif wait_usec < 1000 then
			wait_usec = 1000
		end if

		object sel = socket:select({sock}, {}, {}, 0, wait_usec)
		if sequence(sel) and length(sel) >= 1 and sequence(sel[1]) and sel[1][socket:SELECT_IS_READABLE] then
			object rcv = socket:receive_from(sock, 0)
			if sequence(rcv) and length(rcv) >= 3 and sequence(rcv[3]) then
				sequence ip = parse_a_response(rcv[3], fqdn)
				if length(ip) > 0 then
					mdns_log(sprintf("resolve hit from %s:%d -> %s = %s", {
						rcv[1], rcv[2], fqdn, ip
					}))
					result = ip
					exit
				end if
			end if
		end if

		if time() >= next_retry and time() < deadline then
			socket:send_to(sock, query, MDNS_MCAST_ADDR, MDNS_PORT, 0)
			mdns_log(sprintf("resolve retry -> %s:%d %s A (QU)", {
				MDNS_MCAST_ADDR, MDNS_PORT, fqdn
			}))
			next_retry = time() + 0.5
		end if
	end while

	if length(result) = 0 then
		mdns_log(sprintf("resolve timeout for %s (%dms)", {fqdn, total_ms}))
	end if
	socket:close(sock)
	return result
end function
