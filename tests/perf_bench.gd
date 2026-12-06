extends SceneTree
## CPU and memory costs of the GADS hot paths (headed: texture memory and the GPU need a renderer):
##     python tools/godot.py --script tests/perf_bench.gd
##     python tools/godot.py --script tests/perf_bench.gd -- --only=vram,dab
##
## Sections (each prints "perf: <name> = <value> <unit>" lines; build/perf_results.md gets them all):
##   vram    the hills demo scene (a three-layer terrain and its detail field): the layer texture
##           arrays' bytes and formats, the texture memory the scene adds, its viewport GPU time
##   dab     a 1024 m terrain of 2049 x 2049 vertices in 16 regions with a detail field: ms per
##           sculpt / splat / paint_layer dab, the next frame's flush included
##   tess    the cliff demo's view-dependent tessellation: main-thread ms per refresh it starts
##   query   GADSDisplacementField3D.get_surface_height (ns per sample) and raycast_surface (us)
##   import  a 16-bit grey PNG and an R16 of 8192 x 8192 (tests/data/make_perf_fixtures.py writes
##           them into build/perf/): seconds to GADSHeightImport.load_height
##   deform  GADSDeformationField: ms per frame while its window moves, and per stamp
## Prints numbers only (no budget): compare them before and after a change on the same machine.

const Builder := preload("res://demo/scenes/demo_builder.gd")
const SIZE := Vector2i(1920, 1080)

var _lines: PackedStringArray = []
var _only: PackedStringArray = []


func _initialize() -> void:
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	root.size = Vector2i(640, 360)
	GADSGlobals.ensure_registered()
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--only="):
			_only = arg.trim_prefix("--only=").split(",")
	_run()


func _want(section: String) -> bool:
	return _only.is_empty() or _only.has(section)


func _log(name: String, value: float, unit: String, note := "") -> void:
	var line := "perf: %s = %s %s%s" % [name, ("%.3f" % value) if absf(value) < 1e5 else ("%d" % roundi(value)), unit, ("  (" + note + ")") if not note.is_empty() else ""]
	print(line)
	_lines.append(line)


func _run() -> void:
	await process_frame
	if _want("vram"):
		await _vram()
	if _want("dab"):
		await _dab()
	if _want("tess"):
		await _tess()
	if _want("query"):
		await _query()
	if _want("import"):
		_import()
	if _want("deform"):
		await _deform()
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("res://build"))
	var f := FileAccess.open("res://build/perf_results.md", FileAccess.WRITE)
	f.store_string("# GADS perf_bench\n\n" + RenderingServer.get_video_adapter_name() + "\n\n```\n" + "\n".join(_lines) + "\n```\n")
	f.close()
	quit(0)


static func _median(values: Array) -> float:
	var v := values.duplicate()
	v.sort()
	return v[v.size() / 2] if not v.is_empty() else NAN


func _frames(n: int) -> void:
	for i in n:
		await process_frame


static func _array_bytes(arr: Texture2DArray) -> int:
	if arr == null:
		return 0
	var total := 0
	for i in arr.get_layers():
		total += arr.get_layer_data(i).get_data().size()
	return total


static func _format_name(arr: Texture2DArray) -> String:
	if arr == null:
		return "none"
	var img := arr.get_layer_data(0)
	var names := {Image.FORMAT_RGBA8: "RGBA8", Image.FORMAT_RF: "RF", Image.FORMAT_RH: "RH", Image.FORMAT_DXT1: "DXT1",
		Image.FORMAT_DXT5: "DXT5", Image.FORMAT_RGTC_RG: "RGTC_RG", Image.FORMAT_BPTC_RGBA: "BPTC", Image.FORMAT_ETC2_RGB8: "ETC2"}
	return "%s %dx%d x%d%s" % [names.get(img.get_format(), "format %d" % img.get_format()), img.get_width(), img.get_height(),
		arr.get_layers(), " mips" if img.has_mipmaps() else ""]


# --- Layer texture arrays: memory and GPU time ---------------------------------------------------

func _vram() -> void:
	var vp := SubViewport.new()
	vp.size = SIZE
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(vp)
	RenderingServer.viewport_set_measure_render_time(vp.get_viewport_rid(), true)
	await _frames(10)
	var before := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TEXTURE_MEM_USED)
	var t0 := Time.get_ticks_usec()
	var scene := Builder.build(4)
	var build_ms := (Time.get_ticks_usec() - t0) / 1000.0
	var cam := Camera3D.new()
	scene.add_child(cam)
	t0 = Time.get_ticks_usec()
	vp.add_child(scene)
	var ready_ms := (Time.get_ticks_usec() - t0) / 1000.0
	cam.global_transform = Builder.view_transform([Vector3(-10.0, 4.0, 34.0), Vector3(-4.0, 1.0, 12.0)])
	cam.make_current()
	await _frames(120)
	var terrain := scene.find_child("Terrain", true, false) as GADSTerrain3D
	var arrays := {}
	var mat := terrain.get_material() as ShaderMaterial
	var field := terrain.get_detail_field()
	var total := 0
	var seen := {}
	for src: Array in [["material", mat], ["field", field.get_material() if field != null else null]]:
		if src[1] == null:
			continue
		for ch in ["albedo", "normal", "orm", "height"]:
			var arr := (src[1] as ShaderMaterial).get_shader_parameter("layer_" + ch) as Texture2DArray
			print("  %s layer_%s: %s, %.1f MB%s" % [src[0], ch, _format_name(arr), _array_bytes(arr) / 1048576.0, " (shared)" if seen.has(arr) else ""])
			if arr != null and not seen.has(arr):
				seen[arr] = true
				total += _array_bytes(arr)
	_log("vram.layer_arrays", total / 1048576.0, "MB", "distinct layer arrays of the terrain material and its field")
	var after := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TEXTURE_MEM_USED)
	_log("vram.scene_texture_mem", (after - before) / 1048576.0, "MB", "RENDERING_INFO_TEXTURE_MEM_USED added by the hills scene")
	_log("vram.scene_build_ms", build_ms + ready_ms, "ms", "Builder.build + entering the tree (terrain, arrays, field)")
	t0 = Time.get_ticks_usec()
	terrain.rebuild()
	_log("vram.terrain_rebuild_ms", (Time.get_ticks_usec() - t0) / 1000.0, "ms", "GADSTerrain3D.rebuild() of the hills terrain")
	await _frames(30)
	var gpu := []
	for i in 300:
		await process_frame
		gpu.append(RenderingServer.viewport_get_measured_render_time_gpu(vp.get_viewport_rid()))
	_log("vram.hills_gpu_ms", _median(gpu), "ms", "viewport GPU time, 1920x1080, median of 300 frames")
	vp.queue_free()
	await _frames(5)


# --- Terrain brush ------------------------------------------------------------------------------

func _big_terrain(n: int) -> GADSTerrain3D:
	var t := GADSTerrain3D.new()
	t.name = "PerfTerrain"
	var data := PackedFloat32Array()
	data.resize(n * n)
	for y in n:
		for x in n:
			data[y * n + x] = 0.5 + 0.25 * sin(x * 0.01) * cos(y * 0.013)
	t.heightmap = ImageTexture.create_from_image(Image.create_from_data(n, n, false, Image.FORMAT_RF, data.to_byte_array()))
	t.size = Vector2(n - 1, n - 1) * 0.5
	t.vertex_spacing = 0.5
	t.height_scale = 40.0
	t.chunk_quads = 64
	t.region_size = t.size.x / 4.0
	t.layers = [Builder.ground_material("forest_ground_04"), Builder.ground_material("rocks_ground_05"), Builder.ground_material("gravel_stones")] as Array[ShaderMaterial]
	return t


func _dab() -> void:
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.position = Vector3(0, 60, 0)
	cam.look_at(Vector3(10, 0, 10))
	cam.make_current()
	var t := _big_terrain(2049)
	var t0 := Time.get_ticks_usec()
	root.add_child(t)
	_log("dab.build_ms", (Time.get_ticks_usec() - t0) / 1000.0, "ms", "2049 x 2049 vertices, 16 regions, detail field")
	await _frames(10)
	var kinds := {
		"sculpt": func(p: Vector3) -> void: t.sculpt(p, 8.0, GADSSculpt.Mode.RAISE, 0.5),
		"splat": func(p: Vector3) -> void: t.paint_splatmap(p, 8.0, 1, 0.5),
		"paint_layer": func(p: Vector3) -> void: t.paint_layer(p, 8.0, 2, 0.5),
		"colour": func(p: Vector3) -> void: t.paint_colour(p, 8.0, Color(0.8, 0.6, 0.5), 0.5),
	}
	for kind: String in kinds:
		var dab_ms := []
		var flush_ms := []
		for i in 12:
			var p := Vector3(-40.0 + i * 3.0, 0.0, 20.0 + i * 2.0)
			var a := Time.get_ticks_usec()
			(kinds[kind] as Callable).call(p)
			var b := Time.get_ticks_usec()
			t.flush_edits()
			var c := Time.get_ticks_usec()
			dab_ms.append((b - a) / 1000.0)
			flush_ms.append((c - b) / 1000.0)
			await process_frame
		_log("dab.%s_ms" % kind, _median(dab_ms), "ms", "the dab itself, 8 m radius, median of 12")
		_log("dab.%s_flush_ms" % kind, _median(flush_ms), "ms", "flush_edits() after it (map textures, ground data)")
	# A brush stroke: four overlapping dabs in a frame (mouse motion between redraws), then the flush.
	var frame_ms := []
	for i in 8:
		var a := Time.get_ticks_usec()
		for k in 4:
			t.sculpt(Vector3(10.0 + i * 3.0 + k * 0.8, 0.0, -30.0), 8.0, GADSSculpt.Mode.RAISE, 0.2)
		t.flush_edits()
		frame_ms.append((Time.get_ticks_usec() - a) / 1000.0)
		await process_frame
	_log("dab.sculpt_stroke_frame_ms", _median(frame_ms), "ms", "4 sculpt dabs and the flush, one frame of a stroke, median of 8")
	t.queue_free()
	cam.queue_free()
	await _frames(5)


# --- Runtime tessellation -------------------------------------------------------------------------

func _tess() -> void:
	if not GADSMeshBaker.is_available():
		print("perf: tess skipped (no native library)")
		return
	var vp := SubViewport.new()
	vp.size = Vector2i(960, 540)
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(vp)
	var scene := Builder.build(5)
	var cam := Camera3D.new()
	scene.add_child(cam)
	vp.add_child(scene)
	cam.global_transform = Builder.view_transform([Vector3(1.0, 1.7, -6.0), Vector3(-1.5, 2.0, -13.5)])
	cam.make_current()
	var cliff := scene.find_child("Cliff", true, false) as GADSMeshInstance3D
	var start_ms := []
	for i in 10:
		var wait := Time.get_ticks_msec()
		while cliff.get("_view_baker") != null and Time.get_ticks_msec() - wait < 60000:
			await process_frame
		await process_frame
		var eye := Vector3(1.0 - i * 0.6, 1.7, -6.0 + i * 0.3)
		cam.global_position = eye
		var t0 := Time.get_ticks_usec()
		cliff.call("_start_view", cam, eye, cliff.call("_focal_px", cam))
		start_ms.append((Time.get_ticks_usec() - t0) / 1000.0)
	_log("tess.refresh_main_thread_ms", _median(start_ms), "ms", "main-thread part of a view-dependent refresh of the cliff, median of 10")
	var wait2 := Time.get_ticks_msec()
	while cliff.get("_view_baker") != null and Time.get_ticks_msec() - wait2 < 60000:
		await process_frame
	vp.queue_free()
	await _frames(5)


# --- Gameplay queries -----------------------------------------------------------------------------

func _query() -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(960, 540)
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(vp)
	var scene := Builder.build(4)
	var cam := Camera3D.new()
	scene.add_child(cam)
	vp.add_child(scene)
	cam.global_transform = Builder.view_transform([Vector3(-10.0, 4.0, 34.0), Vector3(-4.0, 1.0, 12.0)])
	cam.make_current()
	await _frames(60)
	var terrain := scene.find_child("Terrain", true, false) as GADSTerrain3D
	var field := terrain.get_detail_field()
	if field == null or field.ground_bake == null:
		print("perf: query skipped (no field ground)")
		vp.queue_free()
		return
	var rect := field.ground_bake.get_rect()
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var points: Array[Vector3] = []
	for i in 20000:
		points.append(Vector3(rect.position.x + rng.randf() * rect.size.x, 0.0, rect.position.y + rng.randf() * rect.size.y))
	field.get_surface_height(points[0]) # warm the caches
	var sum := 0.0
	var t0 := Time.get_ticks_usec()
	for p in points:
		var h := field.get_surface_height(p)
		if not is_nan(h):
			sum += h
	_log("query.get_surface_height_ns", (Time.get_ticks_usec() - t0) * 1000.0 / points.size(), "ns/sample", "20000 random points on the hills field (checksum %.3f)" % sum)
	t0 = Time.get_ticks_usec()
	var hits := 0
	for i in 200:
		var p := points[i]
		var hgt := terrain.get_height(p)
		if is_nan(hgt):
			continue
		var r := field.raycast_surface(p + Vector3(0.3, 2.0, 0.2), p + Vector3(-0.3, -1.0, -0.2))
		if not r.is_empty():
			hits += 1
	_log("query.raycast_surface_us", (Time.get_ticks_usec() - t0) / 200.0, "us/ray", "200 rays 3.1 m long, %d hits" % hits)
	vp.queue_free()
	await _frames(5)


# --- 16-bit height import ------------------------------------------------------------------------

func _import() -> void:
	for entry: Array in [["png16_8k", "res://build/perf/height_8k.png", {}], ["r16_8k", "res://build/perf/height_8k.r16", {}]]:
		if not FileAccess.file_exists(entry[1]):
			print("perf: import %s skipped (run tests/data/make_perf_fixtures.py)" % entry[0])
			continue
		var t0 := Time.get_ticks_usec()
		var img := GADSHeightImport.load_height(entry[1], entry[2])
		var s := (Time.get_ticks_usec() - t0) / 1e6
		var check := img.get_pixel(1234, 4321).r if img != null else NAN
		_log("import.%s_s" % entry[0], s, "s", "%s, texel (1234, 4321) = %.6f" % [str(img.get_size()) if img != null else "failed", check])


# --- Runtime deformation ------------------------------------------------------------------------

func _deform() -> void:
	var holder := Node3D.new()
	root.add_child(holder)
	var walker := Node3D.new()
	holder.add_child(walker)
	var field := GADSDeformationField.new()
	field.size_m = 32.0
	field.resolution = 1024
	holder.add_child(field)
	field.follow = field.get_path_to(walker)
	await _frames(5)
	var frame_ms := []
	for i in 120:
		walker.position = Vector3(i * 0.05, 0, i * 0.03) # about a texel and a half a frame
		var t0 := Time.get_ticks_usec()
		field._process(1.0 / 60.0)
		frame_ms.append((Time.get_ticks_usec() - t0) / 1000.0)
		await process_frame
	_log("deform.moving_frame_ms", _median(frame_ms), "ms", "1024^2 window following a walker, its _process per frame")
	var stamp_ms := []
	for i in 60:
		var t0 := Time.get_ticks_usec()
		field.stamp(walker.position + Vector3(0.5, 0, 0.5), 0.3, 0.05)
		field._process(1.0 / 60.0)
		stamp_ms.append((Time.get_ticks_usec() - t0) / 1000.0)
		await process_frame
	_log("deform.stamp_frame_ms", _median(stamp_ms), "ms", "a 0.3 m footprint stamped, then the frame's _process")
	holder.queue_free()
	await _frames(3)
