--****
-- == eu-web Portable Single-Executable Builder (`tools/web_build.ex`)
--
-- Builds a self-contained `WEB_PROD_BUNDLE` binary by:
-- 1. Transpiling `<pages_dir>/**/*.eup` into `<gen_dir>/` and generating `routes_gen.e`
-- 2. Running `euc -D WEB_PROD_BUNDLE -i . -i <gen_dir> -o <out_exe> <server.ex>`
-- 3. Appending the `"WEB1"` binary overlay containing `<public_dir>/` + index + footer
--

include std/io.e
include std/filesys.e
include std/text.e
include std/map.e

include ext/web/compiler.e
include ext/web/overlay.e

function norm_slashes(sequence path)
	sequence out = path
	for i = 1 to length(out) do
		if out[i] = '\\' then
			out[i] = '/'
		end if
	end for
	return out
end function

function quote_arg(sequence s)
	sequence out = "\""
	for i = 1 to length(s) do
		if s[i] = '"' then
			out &= "\\\""
		else
			out = append(out, s[i])
		end if
	end for
	out = append(out, '"')
	return out
end function

function detect_euc_bin()
	object env_euc = getenv("WEB_EUC")
	if sequence(env_euc) and length(env_euc) > 0 then
		return env_euc
	end if

	sequence cmd = command_line()
	if length(cmd) >= 1 then
		sequence self_dir = filesys:dirname(cmd[1])
		ifdef WINDOWS then
			sequence cand_w = norm_slashes(self_dir) & "/euc.exe"
		elsedef
			sequence cand_u = norm_slashes(self_dir) & "/euc"
		end ifdef
		ifdef WINDOWS then
			if length(self_dir) > 0 and filesys:file_exists(cand_w) then
				return cand_w
			end if
		elsedef
			if length(self_dir) > 0 and filesys:file_exists(cand_u) then
				return cand_u
			end if
		end ifdef
	end if

	ifdef WINDOWS then
		return "euc.exe"
	elsedef
		return "euc"
	end ifdef
end function

procedure print_usage()
	puts(1,
		"Usage: eui tools/web_build.ex <app_dir> [options]\n\n" &
		"Options:\n" &
		"  --app <dir>      Application directory (required unless --server and --pages are set)\n" &
		"  --server <file>  Entry server script (default: <app>/server.ex)\n" &
		"  --pages <dir>    .eup pages directory (default: <app>/pages)\n" &
		"  --public <dir>   Static public directory for WEB1 overlay (default: <app>/public)\n" &
		"  --gen <dir>      Generated .e output directory (default: build_gen)\n" &
		"  -o, --out <exe>  Output executable path (default: <app>/web_app[.exe])\n" &
		"  --euc <path>     Path to threaded_euphoria euc compiler\n" &
		"  -h, --help       Show this help message\n"
	)
end procedure

procedure main()
	sequence args = command_line()
	if length(args) < 3 then
		print_usage()
		abort(0)
	end if

	sequence app_dir = ""
	sequence server_file = ""
	sequence pages_dir = ""
	sequence public_dir = ""
	sequence gen_dir = "build_gen"
	sequence out_exe = ""
	sequence euc_bin = ""

	integer i = 3
	while i <= length(args) do
		sequence a = args[i]
		if equal(a, "-h") or equal(a, "--help") then
			print_usage()
			abort(0)
		elsif equal(a, "--app") and i + 1 <= length(args) then
			app_dir = args[i + 1]
			i += 2
		elsif equal(a, "--server") and i + 1 <= length(args) then
			server_file = args[i + 1]
			i += 2
		elsif equal(a, "--pages") and i + 1 <= length(args) then
			pages_dir = args[i + 1]
			i += 2
		elsif equal(a, "--public") and i + 1 <= length(args) then
			public_dir = args[i + 1]
			i += 2
		elsif equal(a, "--gen") and i + 1 <= length(args) then
			gen_dir = args[i + 1]
			i += 2
		elsif (equal(a, "-o") or equal(a, "--out")) and i + 1 <= length(args) then
			out_exe = args[i + 1]
			i += 2
		elsif equal(a, "--euc") and i + 1 <= length(args) then
			euc_bin = args[i + 1]
			i += 2
		elsif length(a) > 0 and a[1] != '-' and length(app_dir) = 0 then
			app_dir = a
			i += 1
		else
			printf(2, "web_build: unknown or incomplete option: %s\n", {a})
			print_usage()
			abort(1)
		end if
	end while

	if length(app_dir) = 0 and (length(server_file) = 0 or length(pages_dir) = 0) then
		puts(2, "web_build: missing <app_dir> (or provide both --server and --pages)\n\n")
		print_usage()
		abort(1)
	end if

	sequence base_prefix = ""
	if length(app_dir) > 0 then
		app_dir = norm_slashes(app_dir)
		while length(app_dir) > 1 and app_dir[$] = '/' do
			app_dir = app_dir[1 .. $ - 1]
		end while
		base_prefix = app_dir & "/"
	end if

	if length(server_file) = 0 then
		server_file = base_prefix & "server.ex"
	end if
	if length(pages_dir) = 0 then
		pages_dir = base_prefix & "pages"
	end if
	if length(public_dir) = 0 then
		public_dir = base_prefix & "public"
	end if
	if length(out_exe) = 0 then
		ifdef WINDOWS then
			out_exe = base_prefix & "web_app.exe"
		elsedef
			out_exe = base_prefix & "web_app"
		end ifdef
	end if
	if length(euc_bin) = 0 then
		euc_bin = detect_euc_bin()
	end if

	server_file = norm_slashes(server_file)
	pages_dir = norm_slashes(pages_dir)
	public_dir = norm_slashes(public_dir)
	gen_dir = norm_slashes(gen_dir)
	out_exe = norm_slashes(out_exe)

	if not filesys:file_exists(server_file) then
		printf(2, "web_build: server file not found: %s\n", {server_file})
		abort(1)
	end if
	if not filesys:file_exists(pages_dir) then
		printf(2, "web_build: pages directory not found: %s\n", {pages_dir})
		abort(1)
	end if

	-- Ensure output parent directory exists
	sequence out_parent = filesys:dirname(out_exe)
	if length(out_parent) > 0 then
		ifdef WINDOWS then
			for j = 1 to length(out_parent) do
				if out_parent[j] = '/' then
					out_parent[j] = '\\'
				end if
			end for
		end ifdef
		if not filesys:file_exists(out_parent) then
			filesys:create_directory(out_parent, 448, 1)
		end if
	end if

	-- Step 1: Transpile .eup pages -> gen_dir/*.e + gen_dir/routes_gen.e
	printf(1, "[1/3] Transpiling %s -> %s ...\n", {pages_dir, gen_dir})
	if not web_build_project(pages_dir, gen_dir) then
		printf(2, "web_build: transpilation failed: %s\n", {web_compiler_last_error()})
		abort(1)
	end if

	-- Step 2: Compile standalone executable with euc -D WEB_PROD_BUNDLE
	printf(1, "[2/3] Compiling %s -> %s ...\n", {server_file, out_exe})
	sequence euc_cmd = quote_arg(euc_bin) &
		" -D WEB_PROD_BUNDLE" &
		" -i include -i " & quote_arg(gen_dir) &
		" -o " & quote_arg(out_exe) &
		" " & quote_arg(server_file)
	integer rc = system_exec(euc_cmd, 2)
	if rc != 0 then
		printf(2, "web_build: euc failed with exit code %d\n", rc)
		abort(1)
	end if

	-- Step 3: Append "WEB1" binary overlay from public_dir
	integer asset_count = 0
	if filesys:file_exists(public_dir) then
		printf(1, "[3/3] Packing overlay %s -> %s ...\n", {public_dir, out_exe})
		if not web_overlay_pack(out_exe, public_dir) then
			printf(2, "web_build: overlay pack failed: %s\n", {web_overlay_last_error()})
			abort(1)
		end if
		if not web_overlay_has(out_exe) then
			puts(2, "web_build: overlay verification failed (missing WEB1 footer)\n")
			abort(1)
		end if
		if web_overlay_load(out_exe) then
			asset_count = web_overlay_count()
			web_overlay_unload()
		end if
	else
		printf(1, "[3/3] Skipping overlay (public dir not found: %s)\n", {public_dir})
	end if

	atom final_size = filesys:file_length(out_exe)
	printf(1, "Done: %s (%.0f bytes, %d overlay asset(s))\n", {out_exe, final_size, asset_count})
end procedure

main()
