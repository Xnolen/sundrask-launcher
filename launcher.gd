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
const REPO := "michailpresish-eng/sundrask-launcher"
const ITCH_PAGE := "https://xnole.itch.io/sundrask"
const SOURCE_PAGE := "https://github.com/" + REPO

const CONFIG_PATH := "user://launcher.cfg"
const VERSIONS_DIR := "user://versions"
const DOWNLOADS_DIR := "user://downloads"
const INSTALLED_MARK := "installed.json"
const USER_AGENT := "User-Agent: Sundrask-Launcher/" + LAUNCHER_VERSION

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

var _list: OptionButton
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
	if _list.selected >= 0 and _list.selected < _shown.size():
		keep = str(_shown[_list.selected]["tag"])
	_list.clear()
	_shown.clear()
	var newest_seen := false
	for v in _versions:
		if bool(v["pre"]) and not _show_tests.button_pressed and not bool(v["installed"]):
			continue
		var text: String = str(v["title"])
		var marks: PackedStringArray = []
		if bool(v["pre"]):
			marks.append("test")
		if bool(v["installed"]):
			marks.append("installed")
		elif not newest_seen and bool(v["online"]):
			marks.append("new")
		if not bool(v["online"]) and _online:
			marks.append("no longer online")
		if not bool(v["pre"]):
			newest_seen = true
		if not marks.is_empty():
			text += "   (" + ", ".join(marks) + ")"
		_list.add_item(text)
		_shown.append(v)
	var pick := 0
	for i in _shown.size():
		if str(_shown[i]["tag"]) == keep:
			pick = i
	if not _shown.is_empty():
		_list.select(pick)
	_on_version_picked(pick)


func _selected() -> Dictionary:
	if _list.selected < 0 or _list.selected >= _shown.size():
		return {}
	return _shown[_list.selected]


func _on_version_picked(_i: int) -> void:
	var v: Dictionary = _selected()
	_cfg.set_value("launcher", "selected", str(v.get("tag", "")))
	_save_cfg()
	if v.is_empty():
		_notes.text = "No versions yet." if _online else ""
		_main_button.text = "PLAY"
		_main_button.disabled = true
		_delete_button.visible = false
		return
	var head: String = str(v["title"])
	if str(v["date"]) != "":
		head += "  -  " + str(v["date"])
	var notes: String = str(v["notes"]).strip_edges()
	_notes.text = "[b]%s[/b]\n\n%s" % [head, notes.left(4000) if notes != "" else "[color=#8d9099]No notes for this version.[/color]"]
	_refresh_button()


func _refresh_button() -> void:
	var v: Dictionary = _selected()
	var busy: bool = not _job.is_empty()
	_list.disabled = busy
	_delete_button.visible = not v.is_empty() and bool(v.get("installed", false)) and not busy
	if busy:
		_main_button.text = "CANCEL" if str(_job.get("stage", "")) == "download" else "PLEASE WAIT"
		_main_button.disabled = str(_job.get("stage", "")) != "download"
		return
	_main_button.disabled = v.is_empty()
	if v.is_empty():
		return
	if bool(v["installed"]):
		_main_button.text = "PLAY"
	else:
		_main_button.text = "INSTALL" + ("  (%s)" % _mb(int(v["size"])) if int(v["size"]) > 0 else "")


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
		_finish_job("The download failed (%s). Check the connection and try again." % (
				"HTTP %d" % code if result == HTTPRequest.RESULT_SUCCESS else "error %d" % result), BAD)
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
		_job["sha256"] = body.get_string_from_utf8().strip_edges().split(" ", false)[0].to_lower()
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
		warning = "No checksum was published for this version."
	elif FileAccess.get_sha256(part).to_lower() != expected:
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
	return out if out != "" else "_"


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

	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 28)
	add_child(margin)
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 12)
	margin.add_child(col)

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
	_list = OptionButton.new()
	_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_list.custom_minimum_size.y = 36
	_list.item_selected.connect(_on_version_picked)
	row.add_child(_list)
	_delete_button = Button.new()
	_delete_button.text = "Delete"
	_delete_button.tooltip_text = "Remove this version from the computer (saves are kept)"
	_delete_button.pressed.connect(_on_delete)
	row.add_child(_delete_button)

	_notes = RichTextLabel.new()
	_notes.bbcode_enabled = true
	_notes.fit_content = false
	_notes.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_notes.custom_minimum_size.y = 120
	_notes.add_theme_stylebox_override("normal", _box(PANEL, 12))
	_notes.add_theme_color_override("default_color", TEXT)
	col.add_child(_notes)

	_bar = ProgressBar.new()
	_bar.visible = false
	_bar.custom_minimum_size.y = 18
	_bar.show_percentage = false
	_bar.add_theme_stylebox_override("background", _box(PANEL, 0))
	_bar.add_theme_stylebox_override("fill", _box(ACCENT, 0))
	col.add_child(_bar)
	_status = _label("", 14, TEXT)
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(_status)

	_main_button = Button.new()
	_main_button.text = "PLAY"
	_main_button.custom_minimum_size.y = 58
	_main_button.add_theme_font_size_override("font_size", 24)
	_main_button.add_theme_color_override("font_color", BG)
	_main_button.add_theme_color_override("font_hover_color", BG)
	_main_button.add_theme_color_override("font_pressed_color", BG)
	_main_button.add_theme_color_override("font_disabled_color", Color(BG, 0.6))
	_main_button.add_theme_stylebox_override("normal", _box(ACCENT, 0))
	_main_button.add_theme_stylebox_override("hover", _box(ACCENT.lightened(0.15), 0))
	_main_button.add_theme_stylebox_override("pressed", _box(ACCENT.darkened(0.15), 0))
	_main_button.add_theme_stylebox_override("disabled", _box(ACCENT.darkened(0.55), 0))
	_main_button.pressed.connect(_on_main_button)
	col.add_child(_main_button)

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

	_confirm = ConfirmationDialog.new()
	_confirm.ok_button_text = "Delete"
	_confirm.confirmed.connect(_on_delete_confirmed)
	add_child(_confirm)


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
