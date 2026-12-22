extends Control
## Sundrask Launcher
##
## Lists the versions of the game published as GitHub releases of this repository, downloads
## the one you pick, checks its SHA-256 checksum, unpacks it into a folder of its own and starts it.
## Every version stays installed until you delete it, so an old save can always be opened with
## the version it was made in.
##
## What it touches:
##   network  api.github.com (the list of releases) and the GitHub download links of release files
##   disk     its own folder only: ~/.local/share/sundrask-launcher on Linux,
##            %APPDATA%\sundrask-launcher on Windows, ~/Library/Application Support/sundrask-launcher on macOS
## It needs no admin rights and nothing of it keeps running after you close it.
##
## For testing before anything is published:  godot --path . -- --releases-url=http://127.0.0.1:8000/releases.json

const LAUNCHER_VERSION := "1.0.0"
const REPO := "Xnolen/sundrask-launcher"
const ITCH_PAGE := "https://xnole.itch.io/sundrask"
const SOURCE_PAGE := "https://github.com/" + REPO

const CONFIG_PATH := "user://launcher.cfg"
const VERSIONS_DIR := "user://versions"
const DOWNLOADS_DIR := "user://downloads"
const INSTALLED_MARK := "installed.json"
const USER_AGENT := "User-Agent: Sundrask-Launcher/" + LAUNCHER_VERSION

## Your own pictures (optional): put them into the art/ folder of this project.
## Without them the launcher shows the name in text on a plain background.
const LOGO_FILES := ["res://art/logo.png", "res://art/logo.webp", "res://art/logo.svg"]
const BACKGROUND_FILES := ["res://art/background.png", "res://art/background.jpg", "res://art/background.webp", "res://art/background.svg"]
## Pixel art stays sharp when it is scaled (switch off for painted pictures).
const PIXEL_ART := true

const BG := Color("15171b")
const PANEL := Color("1f2228")
const TEXT := Color("e8e6e1")
const DIM := Color("8d9099")
const ACCENT := Color("e0a43a")
const BAD := Color("e2675a")
const GOOD := Color("8fcf7a")

## Every known version, newest first. One entry:
## {tag, title, notes, date, pre, url, file, size, sha256, sha_url, installed, online}
var _versions: Array[Dictionary] = []
var _shown: Array[Dictionary] = []          # what the list shows (test versions may be hidden)
var _newer_launcher := ""
var _online := false

var _cfg := ConfigFile.new()
var _http_list: HTTPRequest
var _http_file: HTTPRequest
var _http_sum: HTTPRequest
var _job: Dictionary = {}                    # the version being installed, empty when idle
var _cancelled := false
var _worker: Thread
var _unpack_done := 0.0                      # 0..1, written by the worker thread

var _pick := -1                              # index in _shown
var _picker: Button
var _picker_title: Label
var _picker_tags: HBoxContainer
var _chevron: Chevron
var _drop: PanelContainer
var _drop_rows: VBoxContainer
var _catcher: Control
var _drop_tween: Tween
var _notes: RichTextLabel
var _bar: ProgressBar
var _status: Label
var _main_button: Button
var _delete_button: Button
var _fullscreen: CheckBox
var _compat: CheckBox
var _close_on_play: CheckBox
var _show_tests: CheckBox
var _extra_args: LineEdit
var _update_link: LinkButton
var _confirm: ConfirmationDialog


func _ready() -> void:
	DirAccess.make_dir_recursive_absolute(VERSIONS_DIR)
	DirAccess.make_dir_recursive_absolute(DOWNLOADS_DIR)
	_cfg.load(CONFIG_PATH)
	_build_ui()
	_http_list = _make_http()
	_http_list.request_completed.connect(_on_list_done)
	_http_file = _make_http()
	_http_file.use_threads = true
	_http_file.timeout = 0.0                 # a big file takes as long as it takes
	_http_file.download_chunk_size = 262144
	_http_file.request_completed.connect(_on_file_done)
	_http_sum = _make_http()
	_http_sum.request_completed.connect(_on_sum_done)
	_versions = _installed_versions()
	_fill_list()
	_fetch_releases()


func _make_http() -> HTTPRequest:
	var h := HTTPRequest.new()
	h.timeout = 30.0
	add_child(h)
	return h


func _process(_delta: float) -> void:
	if _job.is_empty():
		return
	match str(_job.get("stage", "")):
		"download":
			var total: int = _http_file.get_body_size()
			if total <= 0:
				total = int(_job.get("size", 0))
			var got: int = _http_file.get_downloaded_bytes()
			if total > 0:
				_bar.value = 100.0 * float(got) / float(total)
				_say("Downloading %s: %s of %s" % [_job["tag"], _mb(got), _mb(total)])
		"unpack":
			_bar.value = 100.0 * _unpack_done


func _exit_tree() -> void:
	if _worker != null and _worker.is_started():
		_worker.wait_to_finish()


# ------------------------------------------------------------------
# The list of versions
# ------------------------------------------------------------------

func _releases_url() -> String:
	for arg in OS.get_cmdline_user_args() + OS.get_cmdline_args():
		if arg.begins_with("--releases-url="):
			return arg.trim_prefix("--releases-url=")
	return "https://api.github.com/repos/%s/releases?per_page=50" % REPO


func _fetch_releases() -> void:
	if REPO.begins_with("YOUR_") and _releases_url().contains("YOUR_"):
		_say("Set REPO at the top of launcher.gd to your GitHub repository.", BAD)
		return
	_say("Looking for versions...")
	var err: int = _http_list.request(_releases_url(), [USER_AGENT, "Accept: application/vnd.github+json"])
	if err != OK:
		_say("Could not ask GitHub for the versions (error %d)." % err, BAD)


func _on_list_done(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if result != HTTPRequest.RESULT_SUCCESS:
		_say("No connection. You can play the versions you already have.", DIM)
		return
	if code == 403 or code == 429:
		_say("GitHub asks to wait (too many checks from your network). Try again in a while.", BAD)
		return
	if code != 200:
		_say("Could not get the list of versions (HTTP %d)." % code, BAD)
		return
	var data: Variant = JSON.parse_string(body.get_string_from_utf8())
	if not (data is Array):
		_say("GitHub sent something unexpected. Try again later.", BAD)
		return
	_online = true
	var found: Array[Dictionary] = []
	for r in data:
		if not (r is Dictionary) or bool(r.get("draft", false)):
			continue
		var tag: String = str(r.get("tag_name", ""))
		if tag.begins_with("launcher-"):
			var v: String = tag.trim_prefix("launcher-")
			if _newer(v, LAUNCHER_VERSION) and (_newer_launcher == "" or _newer(v, _newer_launcher)):
				_newer_launcher = v
			continue
		var entry: Dictionary = _entry_from_release(r)
		if not entry.is_empty():
			found.append(entry)
	_merge(found)
	_fill_list()
	if _newer_launcher != "":
		_update_link.text = "Launcher %s is out - get it on itch.io" % _newer_launcher
		_update_link.visible = true
	if found.is_empty():
		_say("No versions for %s were published yet." % _platform_name(), DIM)
	else:
		_say("")


## A release with a .zip for this system, or {} when it has none.
func _entry_from_release(r: Dictionary) -> Dictionary:
	var assets: Array = r.get("assets", [])
	var file: Dictionary = {}
	for a in assets:
		var n: String = str(a.get("name", "")).to_lower()
		if n.ends_with(".zip") and _for_this_system(n):
			file = a
			break
	if file.is_empty():
		return {}
	var sha := ""
	var digest: String = str(file.get("digest", ""))
	if digest.begins_with("sha256:"):
		sha = digest.trim_prefix("sha256:").to_lower()
	var sha_url := ""
	for a2 in assets:
		if str(a2.get("name", "")) == str(file["name"]) + ".sha256":
			sha_url = str(a2.get("browser_download_url", ""))
	var tag: String = str(r.get("tag_name", ""))
	return {
		"tag": tag,
		"title": str(r.get("name", "")) if str(r.get("name", "")) != "" else tag,
		"notes": str(r.get("body", "")),
		"date": str(r.get("published_at", "")).left(10),
		"pre": bool(r.get("prerelease", false)),
		"url": str(file.get("browser_download_url", "")),
		"file": str(file["name"]),
		"size": int(file.get("size", 0)),
		"sha256": sha,
		"sha_url": sha_url,
		"installed": _is_installed(tag),
		"online": true,
	}


func _for_this_system(name: String) -> bool:
	match _platform():
		"windows":
			return name.contains("windows") or name.contains("win64") or name.contains("-win")
		"macos":
			return name.contains("macos") or name.contains("mac") or name.contains("osx")
		_:
			return name.contains("linux")


## Online versions first (GitHub sends them newest first), then the installed ones that are not online any more.
func _merge(online: Array[Dictionary]) -> void:
	var tags: Dictionary = {}
	for v in online:
		tags[v["tag"]] = true
	for v in _versions:
		if bool(v["installed"]) and not tags.has(v["tag"]):
			v["online"] = false
			online.append(v)
	_versions = online


func _installed_versions() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for dir in DirAccess.get_directories_at(VERSIONS_DIR):
		var info: Dictionary = _read_mark(VERSIONS_DIR.path_join(dir))
		if info.is_empty():
			continue
		out.append({"tag": str(info.get("tag", dir)), "title": str(info.get("title", dir)),
				"notes": str(info.get("notes", "")), "date": str(info.get("date", "")), "pre": bool(info.get("pre", false)),
				"url": "", "file": "", "size": 0, "sha256": "", "sha_url": "", "installed": true, "online": false})
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["date"]) > str(b["date"]))
	return out


func _fill_list() -> void:
	var keep: String = str(_cfg.get_value("launcher", "selected", ""))
	if _pick >= 0 and _pick < _shown.size():
		keep = str(_shown[_pick]["tag"])
	_shown.clear()
	var newest_seen := false
	for v in _versions:
		if bool(v["pre"]) and not _show_tests.button_pressed and not bool(v["installed"]):
			continue
		var marks: Array = []
		if bool(v["installed"]):
			marks.append("installed")
		elif not newest_seen and bool(v["online"]):
			marks.append("new")
		if bool(v["pre"]):
			marks.append("test")
		if not bool(v["online"]) and _online:
			marks.append("offline")
		if not bool(v["pre"]):
			newest_seen = true
		v["marks"] = marks
		_shown.append(v)
	_pick = 0 if not _shown.is_empty() else -1
	for i in _shown.size():
		if str(_shown[i]["tag"]) == keep:
			_pick = i
	_on_version_picked(_pick)


func _selected() -> Dictionary:
	if _pick < 0 or _pick >= _shown.size():
		return {}
	return _shown[_pick]


func _on_version_picked(_i: int) -> void:
	var v: Dictionary = _selected()
	_cfg.set_value("launcher", "selected", str(v.get("tag", "")))
	_save_cfg()
	_show_in_picker(v)
	if v.is_empty():
		var tests := 0
		for x in _versions:
			if bool(x["pre"]):
				tests += 1
		if tests > 0:
			_notes.text = "There are only test versions so far (%d).\nTurn on \"Show test versions\" in the settings below to see them." % tests
		else:
			_notes.text = "No versions yet." if _online else ""
		_main_button.text = "Play"
		_main_button.disabled = true
		_delete_button.visible = false
		return
	var head: String = str(v["title"])
	if str(v["date"]) != "":
		head += "  -  " + str(v["date"])
	var notes: String = str(v["notes"]).strip_edges()
	_notes.text = "[b]%s[/b]\n\n%s" % [head, notes.left(4000) if notes != "" else "[color=#8d9099]No notes for this version.[/color]"]
	_refresh_button()


# ------------------------------------------------------------------
# The version picker: a button that unfolds the list under it
# ------------------------------------------------------------------

func _show_in_picker(v: Dictionary) -> void:
	_picker_title.text = str(v.get("title", "No versions")) if not v.is_empty() else "No versions"
	for c in _picker_tags.get_children():
		c.queue_free()
	for m in (v.get("marks", []) as Array):
		_picker_tags.add_child(_tag(str(m)))


func _toggle_list() -> void:
	if _drop.visible and _drop.get_meta("open", false):
		_close_list()
	else:
		_open_list()


func _open_list() -> void:
	if _shown.is_empty():
		return
	for c in _drop_rows.get_children():
		c.queue_free()
	for i in _shown.size():
		_drop_rows.add_child(_row(i))
	var r: Rect2 = _picker.get_global_rect()
	var target: float = minf(_shown.size() * (ROW_H + 2.0) + 12.0, 300.0)
	_drop.position = r.position + Vector2(0, r.size.y + 4.0) - get_global_rect().position
	_drop.size = Vector2(r.size.x, 0.0)
	_drop.modulate.a = 0.0
	_drop.visible = true
	_drop.set_meta("open", true)
	_catcher.visible = true
	_animate_list(target, 1.0, PI)


func _close_list() -> void:
	_drop.set_meta("open", false)
	_catcher.visible = false
	_animate_list(0.0, 0.0, 0.0).finished.connect(func() -> void:
		if not _drop.get_meta("open", false):
			_drop.visible = false)


func _animate_list(height: float, alpha: float, turn: float) -> Tween:
	if _drop_tween != null and _drop_tween.is_valid():
		_drop_tween.kill()
	_drop_tween = create_tween().set_parallel().set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
	_drop_tween.tween_property(_drop, "size:y", height, 0.22)
	_drop_tween.tween_property(_drop, "modulate:a", alpha, 0.16)
	_drop_tween.tween_property(_chevron, "rotation", turn, 0.22)
	return _drop_tween


const ROW_H := 40.0

func _row(i: int) -> Button:
	var v: Dictionary = _shown[i]
	var b := Button.new()
	b.custom_minimum_size.y = ROW_H
	b.focus_mode = Control.FOCUS_NONE
	var normal: StyleBoxFlat = _box(Color(PANEL.lightened(0.06), 0.0) if i != _pick else PANEL.lightened(0.08), 0)
	if i == _pick:
		normal.border_width_left = 3
		normal.border_color = ACCENT
	b.add_theme_stylebox_override("normal", normal)
	b.add_theme_stylebox_override("hover", _box(PANEL.lightened(0.14), 0))
	b.add_theme_stylebox_override("pressed", _box(PANEL.lightened(0.18), 0))
	b.pressed.connect(func() -> void:
		_pick = i
		_on_version_picked(i)
		_close_list())
	var line := HBoxContainer.new()
	line.set_anchors_preset(Control.PRESET_FULL_RECT)
	line.add_theme_constant_override("separation", 6)
	line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var pad := Control.new()
	pad.custom_minimum_size.x = 8
	pad.mouse_filter = Control.MOUSE_FILTER_IGNORE
	line.add_child(pad)
	var title_l := _label(str(v["title"]), 15, TEXT if bool(v["installed"]) else TEXT.darkened(0.15))
	title_l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title_l.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	title_l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	line.add_child(title_l)
	for m in (v.get("marks", []) as Array):
		line.add_child(_tag(str(m)))
	if not bool(v["installed"]) and int(v.get("size", 0)) > 0:
		var mb := _label(_mb(int(v["size"])), 12, DIM)
		mb.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		mb.mouse_filter = Control.MOUSE_FILTER_IGNORE
		line.add_child(mb)
	var pad2 := pad.duplicate()
	line.add_child(pad2)
	b.add_child(line)
	return b


## A small coloured label: installed / new / test / offline.
func _tag(kind: String) -> Control:
	var color: Color = {"installed": GOOD, "new": ACCENT, "test": DIM, "offline": BAD}.get(kind, DIM)
	var p := PanelContainer.new()
	var st := StyleBoxFlat.new()
	st.bg_color = Color(color, 0.16)
	st.border_color = Color(color, 0.7)
	st.set_border_width_all(1)
	st.set_corner_radius_all(9)
	st.content_margin_left = 7
	st.content_margin_right = 7
	st.content_margin_top = 1
	st.content_margin_bottom = 1
	p.add_theme_stylebox_override("panel", st)
	p.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	p.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var l := _label(kind, 11, color.lightened(0.2))
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	p.add_child(l)
	return p


func _refresh_button() -> void:
	var v: Dictionary = _selected()
	var busy: bool = not _job.is_empty()
	_picker.disabled = busy
	if busy and _drop.visible:
		_close_list()
	_delete_button.visible = not v.is_empty() and bool(v.get("installed", false)) and not busy
	if busy:
		_main_button.text = "Cancel" if str(_job.get("stage", "")) == "download" else "Please wait"
		_main_button.disabled = str(_job.get("stage", "")) != "download"
		return
	_main_button.disabled = v.is_empty()
	if v.is_empty():
		return
	if bool(v["installed"]):
		_main_button.text = "Play"
	else:
		_main_button.text = "Install" + ("  ·  %s" % _mb(int(v["size"])) if int(v["size"]) > 0 else "")


# ------------------------------------------------------------------
# Installing
# ------------------------------------------------------------------

func _on_main_button() -> void:
	if not _job.is_empty():
		if str(_job.get("stage", "")) == "download":
			_cancelled = true
			_http_file.cancel_request()
			DirAccess.remove_absolute(str(_job["part"]))
			_finish_job("Download cancelled.", DIM)
		return
	var v: Dictionary = _selected()
	if v.is_empty():
		return
	if bool(v["installed"]):
		_play(v)
	else:
		_install(v)


func _install(v: Dictionary) -> void:
	if str(v["url"]) == "":
		return
	_job = v.duplicate()
	_job["stage"] = "download"
	_job["part"] = DOWNLOADS_DIR.path_join(str(v["file"]) + ".part")
	_cancelled = false
	DirAccess.remove_absolute(_job["part"])
	_http_file.download_file = _job["part"]
	_bar.value = 0.0
	_bar.visible = true
	var err: int = _http_file.request(str(v["url"]), [USER_AGENT, "Accept: application/octet-stream"])
	if err != OK:
		_finish_job("Could not start the download (error %d)." % err, BAD)
		return
	_say("Downloading %s..." % v["tag"])
	_refresh_button()


func _on_file_done(result: int, code: int, _headers: PackedStringArray, _body: PackedByteArray) -> void:
	if _cancelled or _job.is_empty():
		return
	if result != HTTPRequest.RESULT_SUCCESS or code != 200:
		DirAccess.remove_absolute(str(_job["part"]))
		_finish_job("The download failed: %s. Try again." % (
				"HTTP %d" % code if result == HTTPRequest.RESULT_SUCCESS else _why(result)), BAD)
		return
	if str(_job["sha256"]) == "" and str(_job["sha_url"]) != "":
		_job["stage"] = "checksum"
		_say("Getting the checksum...")
		if _http_sum.request(str(_job["sha_url"]), [USER_AGENT, "Accept: application/octet-stream"]) == OK:
			return
	_start_unpack()


func _on_sum_done(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if _job.is_empty():
		return
	if result == HTTPRequest.RESULT_SUCCESS and code == 200:
		# "sha256sum" writes "<hash>  <file name>"
		var words: PackedStringArray = body.get_string_from_utf8().strip_edges().split(" ", false)
		if not words.is_empty() and words[0].length() == 64 and words[0].is_valid_hex_number():
			_job["sha256"] = words[0].to_lower()
	_start_unpack()


func _start_unpack() -> void:
	_job["stage"] = "unpack"
	_unpack_done = 0.0
	_say("Checking and unpacking %s..." % _job["tag"])
	_refresh_button()
	_worker = Thread.new()
	_worker.start(_verify_and_unpack.bind(_job.duplicate()))


## Runs in a thread: checksum, unpacking into "<tag>.unpacking", then the rename that makes it installed.
func _verify_and_unpack(job: Dictionary) -> void:
	var part: String = ProjectSettings.globalize_path(str(job["part"]))
	var expected: String = str(job["sha256"])
	var warning := ""
	if expected == "":
		DirAccess.remove_absolute(part)
		_done_from_thread.call_deferred("No checksum was published for this version, so it cannot be checked. Not installed.", false)
		return
	if FileAccess.get_sha256(part).to_lower() != expected:
		DirAccess.remove_absolute(part)
		_done_from_thread.call_deferred("The download is damaged or was changed (the checksum does not match). It was deleted.", false)
		return
	var final_dir: String = VERSIONS_DIR.path_join(_safe(str(job["tag"])))
	var temp_dir: String = final_dir + ".unpacking"
	_remove_tree(temp_dir)
	DirAccess.make_dir_recursive_absolute(temp_dir)
	var zip := ZIPReader.new()
	if zip.open(part) != OK:
		_done_from_thread.call_deferred("The downloaded file is not a valid zip.", false)
		return
	var files: PackedStringArray = zip.get_files()
	for i in files.size():
		var name: String = files[i]
		_unpack_done = float(i) / float(maxi(files.size(), 1))
		if not _safe_path(name):
			zip.close()
			_remove_tree(temp_dir)
			_done_from_thread.call_deferred("The zip contains a file outside its own folder (%s). Refused." % name, false)
			return
		var target: String = temp_dir.path_join(name)
		if name.ends_with("/"):
			DirAccess.make_dir_recursive_absolute(target)
			continue
		DirAccess.make_dir_recursive_absolute(target.get_base_dir())
		var f := FileAccess.open(target, FileAccess.WRITE)
		if f == null:
			zip.close()
			_remove_tree(temp_dir)
			_done_from_thread.call_deferred("Could not write %s (is the disk full?)." % name, false)
			return
		f.store_buffer(zip.read_file(name))
		f.close()
	zip.close()
	var exe: String = _find_executable(temp_dir)
	if exe == "":
		_remove_tree(temp_dir)
		_done_from_thread.call_deferred("No game for %s was found in this version." % _platform_name(), false)
		return
	if _platform() != "windows":
		OS.execute("chmod", ["+x", ProjectSettings.globalize_path(temp_dir.path_join(exe))])
	var mark := FileAccess.open(temp_dir.path_join(INSTALLED_MARK), FileAccess.WRITE)
	mark.store_string(JSON.stringify({"tag": job["tag"], "title": job["title"], "notes": job["notes"], "date": job["date"],
			"pre": job["pre"], "exe": exe, "sha256": expected, "installed_at": Time.get_datetime_string_from_system()}, "\t"))
	mark.close()
	_remove_tree(final_dir)
	DirAccess.rename_absolute(temp_dir, final_dir)
	DirAccess.remove_absolute(part)
	_done_from_thread.call_deferred(warning, true)


func _done_from_thread(message: String, ok: bool) -> void:
	if _worker != null:
		_worker.wait_to_finish()
		_worker = null
	var tag: String = str(_job.get("tag", ""))
	if ok:
		for v in _versions:
			if str(v["tag"]) == tag:
				v["installed"] = true
		_finish_job(message if message != "" else "%s is installed. Have fun!" % tag, DIM if message != "" else GOOD)
		_fill_list()
	else:
		_finish_job(message, BAD)


func _finish_job(message: String, color: Color) -> void:
	_job = {}
	_bar.visible = false
	_say(message, color)
	_refresh_button()


# ------------------------------------------------------------------
# Playing and deleting
# ------------------------------------------------------------------

func _play(v: Dictionary) -> void:
	var dir: String = VERSIONS_DIR.path_join(_safe(str(v["tag"])))
	var info: Dictionary = _read_mark(dir)
	var exe: String = ProjectSettings.globalize_path(dir.path_join(str(info.get("exe", ""))))
	if info.is_empty() or not FileAccess.file_exists(exe):
		_say("This version is broken. Delete it and install it again.", BAD)
		return
	var args: PackedStringArray = []
	if _fullscreen.button_pressed:
		args.append("--fullscreen")
	if _compat.button_pressed:
		args.append_array(["--rendering-method", "gl_compatibility"])
	for a in _extra_args.text.split(" ", false):
		args.append(a)
	var pid: int = OS.create_process(exe, args)
	if pid <= 0:
		_say("The game did not start. Try \"Older graphics cards\" below.", BAD)
		return
	if _close_on_play.button_pressed:
		get_tree().quit()
	else:
		_say("Sundrask %s is running." % v["tag"], GOOD)


func _on_delete() -> void:
	var v: Dictionary = _selected()
	if v.is_empty():
		return
	_confirm.dialog_text = "Delete %s from this computer?\nYour saves are kept." % v["title"]
	_confirm.popup_centered()


func _on_delete_confirmed() -> void:
	var v: Dictionary = _selected()
	if v.is_empty():
		return
	_remove_tree(VERSIONS_DIR.path_join(_safe(str(v["tag"]))))
	v["installed"] = false
	if not bool(v["online"]):
		_versions.erase(v)
	_fill_list()
	_say("%s was deleted." % v["tag"], DIM)


# ------------------------------------------------------------------
# Small helpers
# ------------------------------------------------------------------

func _platform() -> String:
	match OS.get_name():
		"Windows":
			return "windows"
		"macOS":
			return "macos"
	return "linux"


func _platform_name() -> String:
	return {"windows": "Windows", "macos": "macOS", "linux": "Linux"}[_platform()]


## The game inside an unpacked version: Sundrask.x86_64 / Sundrask.exe / Sundrask.app (path relative to `dir`).
func _find_executable(dir: String, rel: String = "") -> String:
	var here: String = dir.path_join(rel)
	for f in DirAccess.get_files_at(here):
		var n: String = f.to_lower()
		match _platform():
			"windows":
				if n.ends_with(".exe") and not n.contains(".console."):
					return rel.path_join(f)
			"linux":
				if n.ends_with(".x86_64") or n.ends_with(".arm64") or n.ends_with(".x86_32"):
					return rel.path_join(f)
				# exported into a .zip, Godot names the game after the zip: "Sundrask" next to "Sundrask.pck"
				if f.get_extension() == "" and FileAccess.file_exists(here.path_join(f + ".pck")):
					return rel.path_join(f)
	for d in DirAccess.get_directories_at(here):
		if _platform() == "macos" and d.ends_with(".app"):
			var bin: String = rel.path_join(d).path_join("Contents/MacOS")
			for f2 in DirAccess.get_files_at(dir.path_join(bin)):
				return bin.path_join(f2)
		var deeper: String = _find_executable(dir, rel.path_join(d))
		if deeper != "":
			return deeper
	return ""


func _is_installed(tag: String) -> bool:
	return not _read_mark(VERSIONS_DIR.path_join(_safe(tag))).is_empty()


func _read_mark(dir: String) -> Dictionary:
	var path: String = dir.path_join(INSTALLED_MARK)
	if not FileAccess.file_exists(path):
		return {}
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return data if data is Dictionary else {}


## A tag as a folder name.
func _safe(tag: String) -> String:
	var out := ""
	for ch in tag:
		out += ch if (ch.is_valid_identifier() or ch.is_valid_int() or ch in ".-") else "_"
	if out.replace(".", "") == "":            # "", "." and ".." would point at the versions folder itself or above it
		return "_" + out
	return out


## No absolute paths, no "..", no drive letters: a zip may only fill its own folder.
func _safe_path(name: String) -> bool:
	if name.begins_with("/") or name.begins_with("\\") or name.contains(":"):
		return false
	for part in name.replace("\\", "/").split("/"):
		if part == "..":
			return false
	return true


func _remove_tree(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for f in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(f))
	for d in DirAccess.get_directories_at(path):
		_remove_tree(path.path_join(d))
	DirAccess.remove_absolute(path)


## "1.2.0" newer than "1.1.9"?
func _newer(a: String, b: String) -> bool:
	var pa: PackedStringArray = a.trim_prefix("v").split(".")
	var pb: PackedStringArray = b.trim_prefix("v").split(".")
	for i in maxi(pa.size(), pb.size()):
		var x: int = pa[i].to_int() if i < pa.size() else 0
		var y: int = pb[i].to_int() if i < pb.size() else 0
		if x != y:
			return x > y
	return false


func _why(result: int) -> String:
	match result:
		HTTPRequest.RESULT_CANT_CONNECT, HTTPRequest.RESULT_CANT_RESOLVE, HTTPRequest.RESULT_CONNECTION_ERROR:
			return "no connection"
		HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR:
			return "secure connection failed (is the system clock right?)"
		HTTPRequest.RESULT_DOWNLOAD_FILE_CANT_OPEN, HTTPRequest.RESULT_DOWNLOAD_FILE_WRITE_ERROR:
			return "could not write the file (is the disk full?)"
		HTTPRequest.RESULT_TIMEOUT:
			return "the server stopped answering"
	return "error %d" % result


func _mb(bytes: int) -> String:
	return "%.0f MB" % (float(bytes) / 1048576.0) if bytes >= 10485760 else "%.1f MB" % (float(bytes) / 1048576.0)


func _say(text: String, color: Color = TEXT) -> void:
	_status.text = text
	_status.add_theme_color_override("font_color", color)


func _save_cfg() -> void:
	_cfg.save(CONFIG_PATH)


func _on_setting_changed(_value: Variant = null) -> void:
	_cfg.set_value("launch", "fullscreen", _fullscreen.button_pressed)
	_cfg.set_value("launch", "compatibility", _compat.button_pressed)
	_cfg.set_value("launch", "close_on_play", _close_on_play.button_pressed)
	_cfg.set_value("launch", "extra_args", _extra_args.text)
	var tests_changed: bool = bool(_cfg.get_value("launcher", "show_tests", false)) != _show_tests.button_pressed
	_cfg.set_value("launcher", "show_tests", _show_tests.button_pressed)
	_save_cfg()
	if tests_changed:
		_fill_list()


# ------------------------------------------------------------------
# The window
# ------------------------------------------------------------------

func _build_ui() -> void:
	var bg := ColorRect.new()
	bg.color = BG
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)
	var picture: Texture2D = _first_existing(BACKGROUND_FILES)
	if picture != null:
		var back := TextureRect.new()
		back.texture = picture
		back.set_anchors_preset(Control.PRESET_FULL_RECT)
		back.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		back.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
		back.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST if PIXEL_ART else CanvasItem.TEXTURE_FILTER_LINEAR
		add_child(back)
		var shade := ColorRect.new()          # keeps the text readable over any picture
		shade.color = Color(BG, 0.55)
		shade.set_anchors_preset(Control.PRESET_FULL_RECT)
		add_child(shade)

	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 28)
	add_child(margin)
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 12)
	margin.add_child(col)

	var logo: Texture2D = _first_existing(LOGO_FILES)
	if logo != null:
		var pic := TextureRect.new()
		pic.texture = logo
		pic.custom_minimum_size.y = 120
		pic.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		pic.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		pic.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST if PIXEL_ART else CanvasItem.TEXTURE_FILTER_LINEAR
		col.add_child(pic)
	else:
		var title := Label.new()
		title.text = "SUNDRASK"
		title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		title.add_theme_font_size_override("font_size", 44)
		title.add_theme_color_override("font_color", TEXT)
		col.add_child(title)
		var sub := _label("launcher", 14, DIM)
		sub.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		col.add_child(sub)

	col.add_child(_label("Version", 14, DIM))
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	col.add_child(row)
	_picker = Button.new()
	_picker.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_picker.custom_minimum_size.y = 40
	_picker.focus_mode = Control.FOCUS_NONE
	var pick_style: StyleBoxFlat = _box(Color(PANEL, 0.92), 0)
	pick_style.border_color = PANEL.lightened(0.18)
	pick_style.set_border_width_all(1)
	_picker.add_theme_stylebox_override("normal", pick_style)
	var pick_hover: StyleBoxFlat = pick_style.duplicate()
	pick_hover.border_color = ACCENT
	_picker.add_theme_stylebox_override("hover", pick_hover)
	_picker.add_theme_stylebox_override("pressed", pick_hover)
	_picker.add_theme_stylebox_override("disabled", pick_style)
	_picker.pressed.connect(_toggle_list)
	row.add_child(_picker)
	var inside := HBoxContainer.new()
	inside.set_anchors_preset(Control.PRESET_FULL_RECT)
	inside.add_theme_constant_override("separation", 6)
	inside.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_picker.add_child(inside)
	var lpad := Control.new()
	lpad.custom_minimum_size.x = 6
	lpad.mouse_filter = Control.MOUSE_FILTER_IGNORE
	inside.add_child(lpad)
	_picker_title = _label("", 16, TEXT)
	_picker_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_picker_title.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_picker_title.clip_text = true
	_picker_title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	inside.add_child(_picker_title)
	_picker_tags = HBoxContainer.new()
	_picker_tags.add_theme_constant_override("separation", 4)
	_picker_tags.mouse_filter = Control.MOUSE_FILTER_IGNORE
	inside.add_child(_picker_tags)
	_chevron = Chevron.new()
	_chevron.custom_minimum_size = Vector2(30, 0)
	_chevron.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_chevron.color = DIM
	_chevron.mouse_filter = Control.MOUSE_FILTER_IGNORE
	inside.add_child(_chevron)
	_delete_button = Button.new()
	_delete_button.text = "Delete"
	_delete_button.flat = true
	_delete_button.add_theme_color_override("font_color", DIM)
	_delete_button.add_theme_color_override("font_hover_color", BAD)
	_delete_button.tooltip_text = "Remove this version from the computer (saves are kept)"
	_delete_button.pressed.connect(_on_delete)
	row.add_child(_delete_button)

	_notes = RichTextLabel.new()
	_notes.bbcode_enabled = true
	_notes.fit_content = false
	_notes.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_notes.custom_minimum_size.y = 120
	_notes.add_theme_stylebox_override("normal", _box(Color(PANEL, 0.88), 14))
	_notes.add_theme_color_override("default_color", TEXT)
	col.add_child(_notes)

	_bar = ProgressBar.new()
	_bar.visible = false
	_bar.custom_minimum_size.y = 6
	_bar.show_percentage = false
	_bar.add_theme_stylebox_override("background", _box(Color(PANEL, 0.9), 0))
	_bar.add_theme_stylebox_override("fill", _box(ACCENT, 0))
	col.add_child(_bar)

	var action := HBoxContainer.new()
	action.add_theme_constant_override("separation", 12)
	col.add_child(action)
	_status = _label("", 13, TEXT)
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	action.add_child(_status)
	_main_button = Button.new()
	_main_button.text = "Play"
	_main_button.custom_minimum_size = Vector2(150, 40)
	_main_button.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_main_button.focus_mode = Control.FOCUS_NONE
	_main_button.add_theme_font_size_override("font_size", 17)
	_main_button.add_theme_color_override("font_color", BG)
	_main_button.add_theme_color_override("font_hover_color", BG)
	_main_button.add_theme_color_override("font_pressed_color", BG)
	_main_button.add_theme_color_override("font_disabled_color", Color(TEXT, 0.35))
	for st in [["normal", ACCENT], ["hover", ACCENT.lightened(0.12)], ["pressed", ACCENT.darkened(0.12)], ["disabled", Color(PANEL, 0.9)]]:
		var sb: StyleBoxFlat = _box(st[1], 0)
		sb.set_corner_radius_all(6)
		sb.content_margin_left = 22
		sb.content_margin_right = 22
		_main_button.add_theme_stylebox_override(st[0], sb)
	_main_button.pressed.connect(_on_main_button)
	action.add_child(_main_button)

	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 2)
	box.visible = false
	var fold := Button.new()
	fold.text = "Settings  +"
	fold.flat = true
	fold.alignment = HORIZONTAL_ALIGNMENT_LEFT
	fold.add_theme_color_override("font_color", DIM)
	fold.pressed.connect(func() -> void:
		box.visible = not box.visible
		fold.text = "Settings  -" if box.visible else "Settings  +")
	col.add_child(fold)
	col.add_child(box)
	_fullscreen = _check(box, "Fullscreen", bool(_cfg.get_value("launch", "fullscreen", true)))
	_compat = _check(box, "Older graphics cards (simpler renderer)", bool(_cfg.get_value("launch", "compatibility", false)))
	_close_on_play = _check(box, "Close the launcher when the game starts", bool(_cfg.get_value("launch", "close_on_play", true)))
	_show_tests = _check(box, "Show test versions", bool(_cfg.get_value("launcher", "show_tests", false)))
	var args_row := HBoxContainer.new()
	args_row.add_child(_label("Extra start options ", 14, DIM))
	_extra_args = LineEdit.new()
	_extra_args.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_extra_args.placeholder_text = "for example: --resolution 1600x900"
	_extra_args.text = str(_cfg.get_value("launch", "extra_args", ""))
	_extra_args.text_changed.connect(_on_setting_changed)
	args_row.add_child(_extra_args)
	box.add_child(args_row)

	_update_link = LinkButton.new()
	_update_link.visible = false
	_update_link.add_theme_color_override("font_color", ACCENT)
	_update_link.pressed.connect(func() -> void: OS.shell_open(ITCH_PAGE))
	col.add_child(_update_link)

	var footer := HBoxContainer.new()
	footer.add_theme_constant_override("separation", 14)
	footer.add_child(_label("Launcher %s" % LAUNCHER_VERSION, 12, DIM))
	var src := LinkButton.new()
	src.text = "Source code"
	src.add_theme_font_size_override("font_size", 12)
	src.pressed.connect(func() -> void: OS.shell_open(SOURCE_PAGE))
	footer.add_child(src)
	var folder := LinkButton.new()
	folder.text = "Open the versions folder"
	folder.add_theme_font_size_override("font_size", 12)
	folder.pressed.connect(func() -> void: OS.shell_open(ProjectSettings.globalize_path(VERSIONS_DIR)))
	footer.add_child(folder)
	col.add_child(footer)

	# the unfolding list lies over everything; a click anywhere else folds it
	_catcher = Control.new()
	_catcher.set_anchors_preset(Control.PRESET_FULL_RECT)
	_catcher.visible = false
	_catcher.gui_input.connect(func(e: InputEvent) -> void:
		if e is InputEventMouseButton and e.pressed:
			_close_list())
	add_child(_catcher)
	_drop = PanelContainer.new()
	_drop.visible = false
	_drop.clip_contents = true
	var drop_style: StyleBoxFlat = _box(PANEL.darkened(0.15), 4)
	drop_style.border_color = PANEL.lightened(0.18)
	drop_style.set_border_width_all(1)
	drop_style.shadow_color = Color(0, 0, 0, 0.45)
	drop_style.shadow_size = 10
	_drop.add_theme_stylebox_override("panel", drop_style)
	add_child(_drop)
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_drop.add_child(scroll)
	_drop_rows = VBoxContainer.new()
	_drop_rows.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_drop_rows.add_theme_constant_override("separation", 2)
	scroll.add_child(_drop_rows)

	_confirm = ConfirmationDialog.new()
	_confirm.ok_button_text = "Delete"
	_confirm.confirmed.connect(_on_delete_confirmed)
	add_child(_confirm)


func _first_existing(paths: Array) -> Texture2D:
	for p in paths:
		if ResourceLoader.exists(p):
			return load(p) as Texture2D
	return null


func _label(text: String, size: int, color: Color) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	return l


func _check(parent: Control, text: String, on: bool) -> CheckBox:
	var c := CheckBox.new()
	c.text = text
	c.button_pressed = on
	c.toggled.connect(_on_setting_changed)
	parent.add_child(c)
	return c


func _box(color: Color, pad: int) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = color
	s.set_corner_radius_all(4)
	s.set_content_margin_all(pad)
	return s


## The little arrow of the version picker (it turns when the list unfolds).
class Chevron extends Control:
	var color := Color.WHITE

	func _notification(what: int) -> void:
		if what == NOTIFICATION_RESIZED:
			pivot_offset = size / 2.0

	func _draw() -> void:
		var c: Vector2 = size / 2.0
		draw_polyline(PackedVector2Array([c + Vector2(-6, -3), c + Vector2(0, 3), c + Vector2(6, -3)]), color, 2.0, true)
