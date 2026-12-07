extends SceneTree
## Tests of GADSTerrain3D: heights, chunk LODs and their seams, layer rules, collision, the
## ground data of its detail field, rendering and LOD selection by the engine:
##     python tools/godot.py --script tests/terrain_tests.gd
## Exit code 0 = all passed. Run a subset with: -- --only=name,name

const Harness := preload("res://tests/lib/gads_harness.gd")
const SIZE := Vector2i(640, 360)
const MAP := 129

var h: Harness
var _passed := 0
var _failed := 0


func _initialize() -> void:
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	GADSGlobals.ensure_registered()
	h = Harness.new(self)
	h.make_viewport(SIZE, true)
	_run()


func _run() -> void:
	await process_frame # _initialize runs before the root enters the tree.
	await _test("heights_follow_the_heightmap", test_heights)
	await _test("partitions_into_regions", test_region_grid)
	await _test("persists_regions_to_files", test_region_persistence)
	await _test("region_data_streams_by_distance", test_region_residency)
	await _test("collision_streams_by_distance", test_collision_streaming)
	await _test("sparse_terrain_refuses_edits", test_sparse_edit_refused)
	await _test("sparse_terrain_streaming_off_loads_whole", test_sparse_stream_off)
	if DisplayServer.get_name() != "headless":
		await _test("layer_arrays_compressed_and_shared", test_layer_arrays)
	await _test("edits_resync_only_touched_regions", test_region_edit_sync)
	await _test("validates_chunk_quads_and_region_headers", test_grid_validation)
	await _test("streams_around_every_camera", test_streaming_cameras)
	await _test("imports_heightmaps_as_regions", test_import_regions)
	await _test("chunk_lods_and_skirts", test_lods)
	await _test("layers_by_rules_and_splat_map", test_layers)
	if DisplayServer.get_name() != "headless":
		await _test("control_map_layers_per_texel", test_control_map)
	await _test("surface_paint_round_trips", test_surface_round_trip)
	if DisplayServer.get_name() != "headless":
		await _test("paints_colour_and_wetness", test_surface_paint)
	await _test("collision_matches_the_surface", test_collision)
	await _test("detail_field_ground_data", test_ground_data)
	await _test("holes", test_holes)
	await _test("rebuilds_once_per_change", test_rebuild)
	await _test("streams_chunks_around_the_camera", test_streaming)
	await _test("paints_layers_at_runtime", test_painting)
	await _test("navigation_mesh_follows_the_terrain", test_navigation)
	await _test("occluders_stay_below_the_surface", test_occluders)
	await _test("sculpts_and_paints", test_editing)
	await _test("erodes_and_generates", test_erosion)
	await _test("roads_along_paths", test_roads)
	await _test("impacts_dent_the_ground", test_impact)
	await _test("relief_collider_follows_the_feet", test_relief_collider)
	await _test("native_chunks", test_native_chunks)
	await _test("native_grid", test_native_grid)
	if DisplayServer.get_name() != "headless":
		await _test("renders_front_faces_and_coarser_far_away", test_render)
	print("\nterrain tests: %d passed, %d failed" % [_passed, _failed])
	h.clear_scene()
	h.viewport.queue_free()
	await h.frames(3)
	quit(1 if _failed > 0 else 0)


func _test(test_name: String, fn: Callable) -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--only="):
			var wanted := false
			for part in arg.trim_prefix("--only=").split(","):
				wanted = wanted or test_name.contains(part)
			if not wanted:
				return
	print("\n== %s" % test_name)
	GADSSettings.create_preset(GADSSettings.Preset.HIGH).apply_globals()
	GADSGlobals.set_value(GADSGlobals.DEBUG, Vector4(0, 0.1, 0, 0))
	await fn.call()


func check(condition: bool, what: String) -> void:
	if condition:
		_passed += 1
		print("  ok   %s" % what)
	else:
		_failed += 1
		print("  FAIL %s" % what)


# --- Fixtures -----------------------------------------------------------------------------------

## Hills: smooth bumps plus a steep ridge, 0..1, at heightmap texel (x, y) of a MAP x MAP map.
static func hill(x: float, y: float) -> float:
	var u := x / (MAP - 1)
	var v := y / (MAP - 1)
	var bumps := 0.35 + 0.25 * sin(u * TAU * 2.0) * cos(v * TAU * 1.5)
	var ridge := 0.4 * smoothstep(0.55, 0.62, u) * (1.0 - smoothstep(0.62, 0.9, u))
	return clampf(bumps + ridge, 0.0, 1.0)


static func hill_texture() -> ImageTexture:
	var img := Image.create(MAP, MAP, false, Image.FORMAT_RF)
	for y in MAP:
		for x in MAP:
			img.set_pixel(x, y, Color(hill(x, y), 0, 0))
	return ImageTexture.create_from_image(img)


static func layer_material(tile: float, color: Color) -> ShaderMaterial:
	var img := Image.create(64, 64, false, Image.FORMAT_RF)
	for y in 64:
		for x in 64:
			img.set_pixel(x, y, Color(0.5 + 0.5 * sin(x * 0.4) * sin(y * 0.4), 0, 0))
	img.generate_mipmaps()
	var albedo := Image.create(4, 4, false, Image.FORMAT_RGB8)
	albedo.fill(color)
	return GADSMaterials.create(GADSMaterials.Mapping.WORLD,
		{"height": ImageTexture.create_from_image(img), "albedo": ImageTexture.create_from_image(albedo)},
		{"height_m": 0.04, "height_center": 0.0, "texture_size_m": Vector2(tile, tile)}, GADSMaterials.Quality.POM)


## Stage 1c: the main layer is slice 0 of the layered material's arrays (the layered variant declares
## no main maps of its own). Its source textures survive a save and load (as metadata, read through
## GADSMaterials.get_texture), and a material saved in the old layout (3-slice arrays, main maps as
## separate textures) is upgraded to the new one.
func _check_main_layer_slice(mat: ShaderMaterial, grass: ShaderMaterial, rock: ShaderMaterial, snow: ShaderMaterial) -> void:
	var height_arr := mat.get_shader_parameter("layer_height") as Texture2DArray
	var grass_h := (grass.get_shader_parameter("height_texture") as Texture2D).get_image()
	var slice0 := height_arr.get_layer_data(0)
	# Grass and two extra layers: one slice each (unused layer slots get none).
	check(height_arr.get_layers() == 3 and slice0 != null
		and is_equal_approx(slice0.get_pixel(5, 7).r, grass_h.get_pixel(5, 7).r)
		and is_equal_approx(height_arr.get_layer_data(1).get_pixel(5, 7).r, (rock.get_shader_parameter("height_texture") as Texture2D).get_image().get_pixel(5, 7).r),
		"slice 0 of each layer array is the main layer, slice 1 the first extra layer")
	var path := "user://gads_layered_roundtrip.tres"
	ResourceSaver.save(mat, path)
	var back := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as ShaderMaterial
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	var back_h := GADSMaterials.get_texture(back, "height_texture")
	check(back.get_shader_parameter("height_texture") == null and back_h != null and back_h.get_width() == grass_h.get_width()
		and (back.get_shader_parameter("layer_albedo") as Texture2DArray).get_layers() == 3
		and GADSMeshBaker.displacement_of(back).get("texture") == back_h,
		"a saved layered material keeps its main maps (as layer sources) and its 3-slice arrays")
	check(not GADSMaterials.upgrade_layered(mat), "a material in the current layout is not upgraded")
	# The pre-1c layout: arrays of the extra layers only, the main maps as separate parameters.
	var old := mat.duplicate() as ShaderMaterial
	old.remove_meta(&"gads_layer_sources")
	for channel: String in GADSMaterials.LAYER_CHANNELS:
		var spec: Array = GADSMaterials.LAYER_CHANNELS[channel]
		var extras := []
		for m: ShaderMaterial in [rock, snow, null]:
			extras.append(m.get_shader_parameter(spec[0]) if m != null else null)
		old.set_shader_parameter("layer_" + channel, GADSMaterials.build_layer_array(extras, spec[1], spec[2]))
		old.set_shader_parameter(spec[0], grass.get_shader_parameter(spec[0])) # loaded from the old save
	check(GADSMaterials.upgrade_layered(old), "a layered material in the pre-1c layout is upgraded")
	var up := old.get_shader_parameter("layer_height") as Texture2DArray
	check(up.get_layers() == GADSMaterials.LAYERED_LAYERS + 1 # the old arrays' slices, kept
		and is_equal_approx(up.get_layer_data(0).get_pixel(5, 7).r, grass_h.get_pixel(5, 7).r)
		and is_equal_approx(up.get_layer_data(1).get_pixel(5, 7).r, height_arr.get_layer_data(1).get_pixel(5, 7).r)
		and GADSMaterials.get_texture(old, "height_texture") == grass.get_shader_parameter("height_texture"),
		"the upgrade puts the main map in slice 0 and the old slices after it")


## A 64 m terrain over the hills (40 m high), 0.5 m spacing, 32-quad chunks.
func make_terrain(params := {}) -> GADSTerrain3D:
	var t := GADSTerrain3D.new()
	t.name = "Terrain"
	t.heightmap = hill_texture()
	t.size = Vector2(64, 64)
	t.height_scale = 40.0
	t.vertex_spacing = 0.5
	t.chunk_quads = 32
	t.lod_levels = 5
	t.detail_field = false
	for k: String in params:
		t.set(k, params[k])
	return t


# --- Tests --------------------------------------------------------------------------------------

## GADSReliefCollider3D: a height-field patch around a target on the relief the terrain's detail
## field draws (rays hit get_surface_height() within millimetres, above the terrain's own
## collision on the stones); it follows the target sampling only the new strip, and a teleport
## samples all of it.
func test_relief_collider() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var t := make_terrain({"layers": [grass] as Array[ShaderMaterial], "detail_field": true, "height_scale": 6.0})
	root.add_child(t)
	var marker := Node3D.new()
	marker.position = Vector3(0, 0, 0)
	root.add_child(marker)
	var feet := GADSReliefCollider3D.new()
	feet.target = marker.get_path()
	feet.source = t.get_path()
	feet.spacing = 0.05
	feet.resolution = 33
	feet.collision_layer = 1 << 10
	root.add_child(feet)
	for i in 3:
		await physics_frame
	var first := feet.last_sampled
	var space := marker.get_world_3d().direct_space_state
	var measure := func(centre: Vector3) -> Array:
		var worst := 0.0
		var above := 0
		var hits := 0
		var rng := RandomNumberGenerator.new()
		rng.seed = 5
		for i in 40:
			var p := centre + Vector3(rng.randf_range(-0.7, 0.7), 0, rng.randf_range(-0.7, 0.7))
			var q := PhysicsRayQueryParameters3D.create(p + Vector3(0, 20, 0), p - Vector3(0, 20, 0), 1 << 10)
			var hit := space.intersect_ray(q)
			if hit.is_empty():
				continue
			hits += 1
			worst = maxf(worst, absf(hit["position"].y - t.get_surface_height(p)))
			if hit["position"].y > t.get_height(p) + 0.01:
				above += 1
		return [hits, worst, above]
	var at := measure.call(marker.position) as Array
	print("  %d of 40 rays hit, largest difference to get_surface_height() %.2f mm, %d above the terrain's triangles; %d samples" % [at[0], at[1] * 1000.0, at[2], first])
	check(at[0] == 40 and at[1] < 0.004 and at[2] > 5 and first == 33 * 33, "rays land on the relief (within 4 mm), above the smooth ground on the stones")
	# A character's foot (a 5 cm sphere) falling onto it comes to rest on the relief.
	var body := CharacterBody3D.new()
	var foot := CollisionShape3D.new()
	var ball := SphereShape3D.new()
	ball.radius = 0.05
	foot.shape = ball
	body.add_child(foot)
	body.collision_mask = 1 | (1 << 10)
	root.add_child(body)
	body.global_position = Vector3(0.2, t.get_height(Vector3(0.2, 0, 0.1)) + 0.5, 0.1)
	for i in 90:
		body.velocity.y -= 9.8 / 60.0
		body.velocity.x = 0.0
		body.velocity.z = 0.0
		body.move_and_slide()
		await physics_frame
	var rest := body.global_position
	var bottom := rest.y - ball.radius
	var relief_here := t.get_surface_height(rest) - t.get_height(rest)
	print("  a foot rests %.1f mm above the smooth ground (the relief there: %.1f mm)" % [(bottom - t.get_height(rest)) * 1000.0, relief_here * 1000.0])
	check(body.is_on_floor() and bottom > t.get_height(rest) + 0.5 * relief_here - 0.002 and bottom < t.get_surface_height(rest) + 0.02,
		"a character's foot stands on the relief, not on the smooth ground")
	body.queue_free()
	marker.position += Vector3(0.6, 0, 0.3)
	for i in 2:
		await physics_frame
	var moved := feet.last_sampled
	var after := measure.call(marker.position) as Array
	check(after[0] == 40 and after[1] < 0.004 and moved > 0 and moved < 33 * 33 / 2, "it follows the target, sampling only the new strip (%d samples)" % moved)
	marker.position = Vector3(-10, 0, -12)
	for i in 2:
		await physics_frame
	var far := measure.call(marker.position) as Array
	check(far[0] == 40 and far[1] < 0.004 and feet.last_sampled == 33 * 33, "a teleport samples the whole patch again")
	feet.queue_free()
	marker.queue_free()
	t.queue_free()
	await process_frame


## GADSImpact on a terrain: a permanent dent lowers the heights by its depth at the hit; where a
## deformation field covers the hit, a dent is a deformation mark instead and the heights stay.
func test_impact() -> void:
	var t := make_terrain({"height_scale": 10.0})
	root.add_child(t)
	var spot := Vector3(2.0, 0.0, 2.0)
	var before := t.get_height(spot)
	var hit := GADSImpact.dent_node(t, spot + Vector3(0, 30, 0), Vector3.DOWN, 3.0, 0.5, true)
	var drop := before - t.get_height(spot)
	print("  permanent dent: %s at %s, the ground %.3f m lower" % [hit["kind"], hit["position"], drop])
	check(hit["kind"] == "terrain" and absf(drop - 0.5) < 0.01 and absf(t.get_height(spot + Vector3(4, 0, 0)) - t.get_height(spot + Vector3(4, 0, 0))) == 0.0,
		"a permanent dent lowers the terrain by its depth at the hit")
	var deform := GADSDeformationField.new()
	deform.size_m = 16.0
	deform.resolution = 256
	root.add_child(deform)
	await process_frame
	var other := Vector3(-3.0, 0.0, 1.0)
	var h0 := t.get_height(other)
	hit = GADSImpact.dent_node(t, other + Vector3(0, 30, 0), Vector3.DOWN, 1.0, 0.2)
	var mark := deform.get_depth(Vector3(other.x, h0, other.z))
	print("  covered by a deformation field: %s, mark %.3f m deep, ground moved %.4f m" % [hit["kind"], mark, h0 - t.get_height(other)])
	check(hit["kind"] == "deformation" and absf(mark - 0.2) < 0.02 and t.get_height(other) == h0,
		"under a deformation field a dent is a mark that recovers, the heights stay")
	check(GADSImpact.dent_node(t, Vector3(500, 30, 0), Vector3.DOWN, 1.0, 0.2)["kind"] == "", "a ray that misses dents nothing")
	deform.queue_free()
	t.queue_free()
	await process_frame

func test_heights() -> void:
	var t := make_terrain()
	root.add_child(t)
	check(t.get_extent() == Vector2(64, 64) and t.get_grid_size() == Vector2i(129, 129) and t.get_chunks().size() == 16,
		"64 m at 0.5 m: 129 x 129 vertices in 4 x 4 chunks (%s, %s, %d)" % [t.get_extent(), t.get_grid_size(), t.get_chunks().size()])
	var worst := 0.0
	for z in range(0, 129, 7):
		for x in range(0, 129, 5):
			var p := Vector3(-32.0 + x * 0.5, 0.0, -32.0 + z * 0.5)
			worst = maxf(worst, absf(t.get_height(p) - 40.0 * hill(x, z)))
	print("  largest difference at the vertices %.4f mm" % (worst * 1000.0))
	check(worst < 1e-4, "vertex heights are the heightmap's")
	check(is_nan(t.get_height(Vector3(40, 0, 0))), "no height outside the terrain")
	# Between vertices: the triangles' plane (the diagonal from (1, 0) to (0, 1) of each quad).
	var a := t.get_height(Vector3(-32.0, 0, -32.0))
	var b := t.get_height(Vector3(-31.5, 0, -32.0))
	var c := t.get_height(Vector3(-32.0, 0, -31.5))
	check(absf(t.get_height(Vector3(-31.8, 0, -31.9)) - (a + 0.4 * (b - a) + 0.2 * (c - a))) < 1e-4, "between vertices: the triangle's plane")
	t.position = Vector3(10, 5, -3)
	check(absf(t.get_height(Vector3(10, 0, -3)) - (5.0 + 40.0 * hill(64, 64))) < 1e-4, "heights follow the node's position")
	var n := t.get_normal(Vector3(10 + 0.4 * 32, 0, -3))
	check(n.is_normalized() and n.y > 0.0, "a normal points up out of the ground")
	t.queue_free()
	await process_frame


## Stage 3a region grid: the terrain's maps are partitioned into a sparse grid of fixed-size
## regions addressed by integer Vector2i. A terrain wider than one region splits into the expected
## grid; the default large region keeps the whole terrain as one region; reading heights by world
## position is identical tiled or not; an edit in one region changes that region's slice and leaves
## a far region's untouched; and the coalesced store equals the working view.
func test_region_grid() -> void:
	# A 64 m terrain at 0.5 m is 129 x 129 vertices in 4 x 4 chunks of 32 quads (16 m each). A 16 m
	# region is one chunk, so the maps tile into a 4 x 4 region grid. The default (1024 m) is far
	# wider than the terrain, so the whole terrain is a single region (the byte-identical path).
	var t := make_terrain({"region_size": 16.0})
	root.add_child(t)
	var whole := make_terrain({"region_size": 1024.0})
	root.add_child(whole)
	check(t.get_region_grid() == Vector2i(4, 4) and whole.get_region_grid() == Vector2i(1, 1),
		"64 m tiles into 4 x 4 regions at 16 m, one region at 1024 m (%s, %s)" % [t.get_region_grid(), whole.get_region_grid()])
	# Reading by world position is the same whether the maps are tiled into regions or not.
	var worst := 0.0
	for z in range(0, 129, 11):
		for x in range(0, 129, 9):
			var p := Vector3(-32.0 + x * 0.5, 0.0, -32.0 + z * 0.5)
			worst = maxf(worst, absf(t.get_height(p) - whole.get_height(p)))
	print("  largest height difference tiled vs whole %.6f mm" % (worst * 1000.0))
	check(worst < 1e-5, "heights read the same tiled into regions or not")
	# The coalesced store equals the working heightmap view and has one float per vertex.
	t.make_heights_editable()
	var coalesced: PackedFloat32Array = t._region_coalesce("height")
	var view: PackedFloat32Array = t._src["data"]
	var same := coalesced.size() == view.size() and coalesced.size() == 129 * 129
	for i in range(0, view.size(), 101):
		same = same and absf(coalesced[i] - view[i]) < 1e-7
	check(same, "the regions coalesce back to the whole heightmap exactly (%d texels)" % coalesced.size())
	# An edit in one region changes that region's slice and leaves a far region's untouched.
	var near := Vector3(-28.0, 0, -28.0) # grid vertex (8, 8): the (0, 0) region
	var far := Vector3(28.0, 0, 28.0)    # grid vertex (120, 120): the (3, 3) region
	var rn := t._region_of_vertex(int((near.x + 32.0) / 0.5), int((near.z + 32.0) / 0.5))
	var rf := t._region_of_vertex(int((far.x + 32.0) / 0.5), int((far.z + 32.0) / 0.5))
	check(rn == Vector2i(0, 0) and rf == Vector2i(3, 3), "world positions map to their region (%s, %s)" % [rn, rf])
	var before_near: PackedFloat32Array = (t._region_slice(rn, "height") as PackedFloat32Array).duplicate()
	var before_far: PackedFloat32Array = (t._region_slice(rf, "height") as PackedFloat32Array).duplicate()
	t.sculpt(near, 2.0, GADSSculpt.Mode.RAISE, 3.0)
	var after_near: PackedFloat32Array = t._region_slice(rn, "height")
	var after_far: PackedFloat32Array = t._region_slice(rf, "height")
	var near_changed := before_near.size() == after_near.size() and after_near.size() > 0
	var near_diff := 0.0
	for i in mini(before_near.size(), after_near.size()):
		near_diff = maxf(near_diff, absf(before_near[i] - after_near[i]))
	near_changed = near_changed and near_diff > 1e-4
	var far_same := before_far.size() == after_far.size()
	for i in mini(before_far.size(), after_far.size()):
		far_same = far_same and absf(before_far[i] - after_far[i]) < 1e-9
	check(near_changed and far_same, "a sculpt in region %s changes its slice, region %s untouched" % [rn, rf])
	# The edit shows at the sculpted spot in world space and nowhere in the far region.
	check(t.get_height(near) > whole.get_height(near) + 0.1 and absf(t.get_height(far) - whole.get_height(far)) < 1e-5,
		"the edit reads back at the sculpt and not in the far region")
	t.queue_free()
	whole.queue_free()
	await process_frame


## Lists the files under [param dir] whose name starts with [param prefix] and ends in [param ext].
static func _dir_files(dir: String, prefix: String, ext: String) -> PackedStringArray:
	var out := PackedStringArray()
	var da := DirAccess.open(dir)
	if da == null:
		return out
	for f in da.get_files():
		if f.begins_with(prefix) and f.get_extension() == ext:
			out.append(f)
	return out


## Removes a temp directory and its files (test cleanup).
static func _clear_dir(dir: String) -> void:
	var da := DirAccess.open(dir)
	if da != null:
		for f in da.get_files():
			da.remove(f)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(dir))


## Stage 3b per-region persistence: save_regions() writes one GADSTerrainRegion resource per region;
## load_regions() reassembles the maps from them and rebuilds. (a) A multi-region terrain with a
## sculpt, a splat paint and a hole round-trips -- cleared and reloaded, heights, weights and holes
## read back identical by world position, and the coalesced maps are byte-identical. (b) A terrain
## loaded from region files equals the same terrain imported from a whole heightmap and splat (the
## source maps are byte-identical). load_regions() is false when no region files are present.
func test_region_persistence() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	# --- (a) round-trip with edits over a 4 x 4 region grid (16 m regions tile the 64 m terrain). ---
	var dir := "user://gads_region_persist_a"
	_clear_dir(dir)
	var t := make_terrain({"layers": [grass, rock] as Array[ShaderMaterial], "region_size": 16.0, "height_scale": 20.0})
	root.add_child(t)
	check(t.get_region_grid() == Vector2i(4, 4), "a 16 m region tiles the 64 m terrain into 4 x 4 regions (%s)" % t.get_region_grid())
	# Edits in different regions: a sculpt (height), a splat paint (weights) and a hole.
	t.sculpt(Vector3(-24, 0, -24), 3.0, GADSSculpt.Mode.RAISE, 4.0)
	t.paint_splatmap(Vector3(20, 0, 20), 3.0, 1, 1.0)
	t.cut_holes(Vector3(0, 0, 8), 1.5)
	t.flush_edits()
	# Compare against a rebuilt terrain: load_regions() always rebuilds, and a rebuild re-derives the
	# per-vertex weight cache from the (quantized) splat map, so its weights are the ones that
	# persist. (In-memory, before a rebuild, the cache can still hold pre-splat rule weights the
	# native builder does not refresh -- a quirk of the editing path, not of what is saved.)
	t.rebuild()
	var probes := PackedVector3Array()
	var rng := RandomNumberGenerator.new()
	rng.seed = 23
	for i in 80:
		probes.append(Vector3(rng.randf_range(-31, 31), 0, rng.randf_range(-31, 31)))
	var h_before := PackedFloat32Array()
	var w_before: Array[Vector2] = []
	var hole_before: Array[bool] = []
	for p in probes:
		h_before.append(t.get_height(p))
		w_before.append(t.get_layer_weights(p))
		hole_before.append(t.is_hole(p))
	var err := t.save_regions(dir)
	var files := _dir_files(dir, "region_", "res")
	check(err == OK and files.size() == 16, "save_regions() wrote one file per region (%d files, err %d)" % [files.size(), err])
	# Clear: a terrain configured on purpose with the wrong geometry and no heightmap; load restores it.
	var l := make_terrain({"region_size": 1024.0, "vertex_spacing": 1.0, "height_scale": 20.0})
	l.heightmap = null
	root.add_child(l)
	var ok := l.load_regions(dir)
	check(ok and l.get_region_grid() == Vector2i(4, 4) and l.get_grid_size() == t.get_grid_size(),
		"load_regions() restored the grid from the files (%s, %s)" % [l.get_region_grid(), l.get_grid_size()])
	var worst_h := 0.0
	var worst_w := 0.0
	var holes_ok := true
	for i in probes.size():
		worst_h = maxf(worst_h, absf(l.get_height(probes[i]) - h_before[i]))
		worst_w = maxf(worst_w, l.get_layer_weights(probes[i]).distance_to(w_before[i]))
		holes_ok = holes_ok and l.is_hole(probes[i]) == hole_before[i]
	print("  round-trip: largest height difference %.6f mm, weight %.6f; holes match %s" % [worst_h * 1000.0, worst_w, holes_ok])
	check(worst_h < 1e-5 and worst_w < 1e-6 and holes_ok, "heights, weights and holes read back identical by world position")
	# The coalesced maps are byte-identical (the store reassembles to the same arrays).
	var maps_same := true
	for pair in [["height", 1], ["splat", 4], ["holes", 1]]:
		var a: Variant = t._region_coalesce(pair[0])
		var b: Variant = l._region_coalesce(pair[0])
		maps_same = maps_same and a.size() == b.size() and a.size() > 0
		for i in range(0, a.size(), 97):
			maps_same = maps_same and absf(float(a[i]) - float(b[i])) < 1e-7
	check(maps_same, "the reloaded height, splat and hole maps are byte-identical")
	t.queue_free()
	l.queue_free()
	await process_frame
	# --- (b) a terrain loaded from region files equals the same terrain imported whole. ---
	var dir_b := "user://gads_region_persist_b"
	_clear_dir(dir_b)
	var splat := Image.create(16, 16, false, Image.FORMAT_RGBA8)
	splat.fill(Color(0, 0, 0, 1))
	splat.fill_rect(Rect2i(0, 0, 8, 16), Color(1, 0, 0, 1)) # the second layer on the -X half
	var whole := make_terrain({"layers": [grass, rock] as Array[ShaderMaterial], "region_size": 16.0,
		"height_scale": 20.0, "splatmap": ImageTexture.create_from_image(splat)})
	root.add_child(whole)
	check(whole.save_regions(dir_b) == OK, "the whole-imported terrain saves its regions")
	var loaded := make_terrain({"region_size": 16.0, "height_scale": 20.0})
	loaded.heightmap = null
	root.add_child(loaded)
	check(loaded.load_regions(dir_b), "a second terrain loads those region files")
	var worst := 0.0
	var wworst := 0.0
	for p in probes:
		worst = maxf(worst, absf(loaded.get_height(p) - whole.get_height(p)))
		wworst = maxf(wworst, loaded.get_layer_weights(p).distance_to(whole.get_layer_weights(p)))
	# The source maps are byte-identical, so the two terrains are the same import.
	var src_same: bool = (whole._src["data"] as PackedFloat32Array).size() == (loaded._src["data"] as PackedFloat32Array).size()
	var sb: PackedFloat32Array = whole._src["data"]
	var sl: PackedFloat32Array = loaded._src["data"]
	for i in range(0, sb.size(), 53):
		src_same = src_same and sb[i] == sl[i]
	var splat_same: bool = (whole._splat["data"] as PackedFloat32Array).size() == (loaded._splat["data"] as PackedFloat32Array).size()
	var pb: PackedFloat32Array = whole._splat["data"]
	var pl: PackedFloat32Array = loaded._splat["data"]
	for i in range(0, pb.size(), 53):
		splat_same = splat_same and pb[i] == pl[i]
	print("  vs whole import: height %.6f mm, weight %.6f; _src identical %s, _splat identical %s" % [worst * 1000.0, wworst, src_same, splat_same])
	check(worst < 1e-5 and wworst < 1e-6 and src_same and splat_same, "a terrain loaded from region files equals the same terrain imported whole")
	# No files: load_regions() is false and changes nothing.
	var empty := make_terrain()
	root.add_child(empty)
	check(not empty.load_regions("user://gads_region_persist_none"), "load_regions() is false when no region files are present")
	whole.queue_free()
	loaded.queue_free()
	empty.queue_free()
	await process_frame
	_clear_dir(dir)
	_clear_dir(dir_b)


## A per-vertex height map (FORMAT_RF, nx x nx) with smooth relief plus a gentle ramp, built from a
## flat array (fast; set_pixel on half a million texels would not be).
static func _ramp_height(nx: int) -> Image:
	var data := PackedFloat32Array()
	data.resize(nx * nx)
	for y in nx:
		for x in nx:
			var u := float(x) / (nx - 1)
			var v := float(y) / (nx - 1)
			data[y * nx + x] = clampf(0.3 + 0.2 * sin(u * TAU * 3.0) * cos(v * TAU * 2.0) + 0.15 * u, 0.0, 1.0)
	return Image.create_from_data(nx, nx, false, Image.FORMAT_RF, data.to_byte_array())


## A per-vertex splat map (RGBA8, nx x nx): R a gradient along +X, G along +Z, so layer weights vary
## smoothly everywhere and a bilinear read straddling a region boundary is a real test of the apron.
static func _gradient_splat(nx: int) -> Image:
	var bytes := PackedByteArray()
	bytes.resize(nx * nx * 4)
	for y in nx:
		for x in nx:
			var k := (y * nx + x) * 4
			bytes[k] = int(roundf(float(x) / (nx - 1) * 255.0))
			bytes[k + 1] = int(roundf(float(y) / (nx - 1) * 255.0))
			bytes[k + 2] = 0
			bytes[k + 3] = 255
	return Image.create_from_data(nx, nx, false, Image.FORMAT_RGBA8, bytes)


## The float count of the resident height tiles (the sparse memory footprint).
static func _resident_height_floats(t: GADSTerrain3D) -> int:
	var total := 0
	for coord: Vector2i in t.get_resident_regions():
		total += (t._region_slice(coord, "height") as PackedFloat32Array).size()
	return total


## Stage 4a sparse region-DATA residency: a region-file-backed STREAMING terrain bigger than the
## stream radius keeps only the near regions' map tiles in memory and loads / frees the rest by
## distance. (a) After settling at one corner only a bounded handful of regions is resident and the
## far corner is not; (b) heights and weights sampled near the camera match a full-resident reference
## exactly, including a probe straddling a region border (the one-texel apron); (c) flying to the far
## corner reloads its regions and frees the near ones, and reads there are correct; (d) peak resident
## tile memory stays far below the whole map.
func test_region_residency() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	var dir := "user://gads_region_residency"
	_clear_dir(dir)
	# A 256 m terrain at 0.5 m is 513 x 513 vertices in 16 x 16 chunks of 32 quads (16 m). A 32 m
	# region is 2 chunks, so the maps tile into an 8 x 8 grid (64 regions). Per-vertex height and
	# splat so the files are one texel per vertex (the sparse path's requirement).
	var nx := 513
	var height_img := _ramp_height(nx)
	var splat_img := _gradient_splat(nx)
	# Reference: a whole-resident, non-streaming terrain with the same maps.
	var ref := GADSTerrain3D.new()
	ref.name = "RefTerrain"
	ref.heightmap = ImageTexture.create_from_image(height_img)
	ref.splatmap = ImageTexture.create_from_image(splat_img)
	ref.size = Vector2(256, 256)
	ref.height_scale = 30.0
	ref.vertex_spacing = 0.5
	ref.chunk_quads = 32
	ref.lod_levels = 5
	ref.detail_field = false
	ref.layers = [grass, rock] as Array[ShaderMaterial]
	ref.region_size = 32.0
	root.add_child(ref)
	check(ref.get_grid_size() == Vector2i(513, 513) and ref.get_region_grid() == Vector2i(8, 8),
		"a 256 m terrain is 513 x 513 in an 8 x 8 region grid (%s, %s)" % [ref.get_grid_size(), ref.get_region_grid()])
	check(ref.save_regions(dir) == OK and _dir_files(dir, "region_", "res").size() == 64, "it saves 64 per-region files")
	var whole_floats := 513 * 513 # the whole height map, one float per vertex
	# A streaming terrain loads the same files sparsely around a camera at the -X / -Z corner.
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-120, 30, -120)
	var t := GADSTerrain3D.new()
	t.name = "StreamTerrain"
	t.height_scale = 30.0
	t.vertex_spacing = 0.5
	t.chunk_quads = 32
	t.lod_levels = 5
	t.stream_radius = 24.0
	t.layers = [grass, rock] as Array[ShaderMaterial]
	t.detail_field = true
	holder.add_child(t)
	t.stream_camera = t.get_path_to(cam)
	check(t.load_regions(dir) and t.get_grid_size() == Vector2i(513, 513) and t.get_region_grid() == Vector2i(8, 8),
		"the streaming terrain loads the region files (grid %s)" % t.get_region_grid())
	await _settle(t)
	# (a) Only a bounded handful of regions is resident; the far corner is not.
	var resident: Array = t.get_resident_regions()
	var far_region := Vector2i(7, 7)
	print("  %d of 64 regions resident near the -X / -Z corner: %s" % [resident.size(), resident])
	check(resident.size() >= 1 and resident.size() <= 16 and not resident.has(far_region),
		"only near regions are resident (%d of 64), the far corner is not" % resident.size())
	check(t.get_chunks().size() > 0, "chunks built near the camera (%d)" % t.get_chunks().size())
	# (d) Peak resident tile memory is far below the whole map.
	var resident_floats := _resident_height_floats(t)
	print("  resident height tiles %d floats, whole map %d (%.1f %%)" % [resident_floats, whole_floats, 100.0 * resident_floats / whole_floats])
	check(resident_floats > 0 and resident_floats < whole_floats / 4, "resident tile memory is a fraction of the whole map (%d vs %d)" % [resident_floats, whole_floats])
	# (b) Heights and weights near the camera match the full-resident reference, border-correct.
	var rng := RandomNumberGenerator.new()
	rng.seed = 41
	var worst_h := 0.0
	var worst_w := 0.0
	var n := 0
	for i in 200:
		var p := Vector3(cam.position.x + rng.randf_range(-20, 20), 0, cam.position.z + rng.randf_range(-20, 20))
		if is_nan(t.get_height(p)) or is_nan(ref.get_height(p)):
			continue
		n += 1
		worst_h = maxf(worst_h, absf(t.get_height(p) - ref.get_height(p)))
		worst_w = maxf(worst_w, t.get_layer_weights(p).distance_to(ref.get_layer_weights(p)))
	print("  near the camera (%d samples): largest height difference %.6f mm, weight %.6f" % [n, worst_h * 1000.0, worst_w])
	check(n > 100 and worst_h < 1e-4 and worst_w < 1e-4, "heights and weights near the camera match the full-resident reference")
	# A probe straddling a region boundary (world x = -96 m is the (0,*) -> (1,*) edge) reads vertices
	# from two different region tiles: the apron carries the neighbour's boundary texel.
	var border := Vector3(-96.3, 0, -110.0)
	var border2 := border + Vector3(0.6, 0, 0)
	check(absf(t.get_height(border) - ref.get_height(border)) < 1e-4 and absf(t.get_height(border2) - ref.get_height(border2)) < 1e-4,
		"a height straddling a region boundary is border-correct (the apron)")
	# The detail field's ground window is a bake around the camera, read from the resident tiles.
	var field := t.get_detail_field()
	var bake := field.ground_bake if field != null else null
	check(bake != null and field.visible and bake.get_rect().has_point(Vector2(cam.position.x, cam.position.z)),
		"the detail field's ground window followed the camera, built from resident tiles")
	# (c) Fly to the far corner: its regions load, the near ones free, reads there are correct.
	cam.position = Vector3(120, 30, 120)
	await _settle(t)
	var resident2: Array = t.get_resident_regions()
	print("  after flying to the +X / +Z corner: %s" % [resident2])
	check(resident2.has(far_region) and not resident2.has(Vector2i(0, 0)) and resident2.size() <= 16,
		"approaching the far corner reloaded its regions and freed the near ones")
	var worst2 := 0.0
	var m := 0
	for i in 150:
		var p := Vector3(114 + rng.randf_range(-12, 12), 0, 114 + rng.randf_range(-12, 12))
		if is_nan(t.get_height(p)) or is_nan(ref.get_height(p)):
			continue
		m += 1
		worst2 = maxf(worst2, absf(t.get_height(p) - ref.get_height(p)))
	print("  at the far corner (%d samples): largest height difference %.6f mm" % [m, worst2 * 1000.0])
	check(m > 100 and worst2 < 1e-4, "a reloaded region reads correctly")
	holder.queue_free()
	ref.queue_free()
	await process_frame
	_clear_dir(dir)


## Stage 4 collision at scale: a region-file-backed streaming terrain builds a per-chunk collision
## shape only for the chunks near the camera (no whole-terrain height shape), and frees them as the
## camera moves on -- so collision costs a bounded ring, like the data and the chunks. Builds on the
## same sparse residency as test_region_residency.
func test_collision_streaming() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var dir := "user://gads_collision_stream"
	_clear_dir(dir)
	# A 128 m terrain at 0.5 m is 257 x 257 vertices in 8 x 8 chunks of 32 quads (16 m); a 32 m
	# region is 2 chunks, a 4 x 4 region grid. Per-vertex maps so the files are the sparse path.
	var nx := 257
	var src := GADSTerrain3D.new()
	src.name = "CollisionSrc"
	src.heightmap = ImageTexture.create_from_image(_ramp_height(nx))
	src.size = Vector2(128, 128)
	src.height_scale = 20.0
	src.vertex_spacing = 0.5
	src.chunk_quads = 32
	src.detail_field = false
	src.layers = [grass] as Array[ShaderMaterial]
	src.region_size = 32.0
	root.add_child(src)
	check(src.save_regions(dir) == OK and _dir_files(dir, "region_", "res").size() == 16, "the source saved 16 region files")
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-56, 20, -56) # the -X / -Z corner
	var t := GADSTerrain3D.new()
	t.name = "CollisionStream"
	t.height_scale = 20.0
	t.vertex_spacing = 0.5
	t.chunk_quads = 32
	t.stream_radius = 20.0
	t.collision = true
	t.detail_field = false
	t.layers = [grass] as Array[ShaderMaterial]
	holder.add_child(t)
	t.stream_camera = t.get_path_to(cam)
	check(t.load_regions(dir), "the streaming terrain loaded the region files")
	await _settle(t)
	# Streaming: per-chunk shapes, no whole-terrain shape; one shape per built chunk, near the camera.
	var near_shapes: Array = t._shapes.keys()
	var near_corner := Vector2i(0, 0)
	var far_corner := Vector2i(7, 7)
	print("  collision shapes near the -X / -Z corner: %d (%s)" % [near_shapes.size(), near_shapes])
	check(t._whole_shape == null, "a streaming terrain has no whole-terrain collision shape")
	check(near_shapes.size() > 0 and near_shapes.size() == t.get_chunks().size(), "one collision shape per streamed chunk (%d shapes, %d chunks)" % [near_shapes.size(), t.get_chunks().size()])
	check(near_shapes.has(near_corner) and not near_shapes.has(far_corner), "collision is built at the camera's corner, not the far one")
	# The streamed shape at the camera's chunk is a real height shape attached to the body.
	var cs := t._shapes[near_corner] as CollisionShape3D
	check(cs != null and cs.shape != null and cs.get_parent() == t.get_collision_body(), "the streamed collision shape is on the terrain body")
	# Fly to the far corner: collision follows -- built there, freed at the near corner.
	cam.position = Vector3(56, 20, 56)
	await _settle(t)
	var far_shapes: Array = t._shapes.keys()
	print("  after flying to the +X / +Z corner: %d shapes (%s)" % [far_shapes.size(), far_shapes])
	check(far_shapes.has(far_corner) and not far_shapes.has(near_corner) and far_shapes.size() <= 16,
		"collision followed the camera (built far, freed near)")
	holder.queue_free()
	src.queue_free()
	await process_frame
	_clear_dir(dir)


## Audit I10: chunk_quads must be a power of two (the chunk builders' LOD index math): a script value
## is snapped (with a warning, expected) and the chunks build at every LOD; a region file whose header
## carries an invalid chunk_quads or size is refused by load_regions (an error, expected).
func test_grid_validation() -> void:
	check(GADSTerrain3D._snap_chunk_quads(48) == 32 and GADSTerrain3D._snap_chunk_quads(100) == 128
			and GADSTerrain3D._snap_chunk_quads(64) == 64 and GADSTerrain3D._snap_chunk_quads(1) == 8
			and GADSTerrain3D._snap_chunk_quads(100000) == 256, "chunk_quads snaps to the nearest power of two in 8..256")
	var t := make_terrain({"lod_levels": 8})
	t.chunk_quads = 48
	root.add_child(t)
	check(t.chunk_quads == 32 and t.get_chunks().size() == 16, "chunk_quads 48 became 32, and the chunks built (%d)" % t.get_chunks().size())
	var lods_ok := true
	for c in t.get_chunks():
		var mesh := c.mesh as ArrayMesh
		var count := (mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
		for idx in (mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX] as PackedInt32Array):
			lods_ok = lods_ok and idx >= 0 and idx < count
	check(lods_ok, "every chunk index is a valid vertex")
	var dir := "user://gads_bad_header"
	_clear_dir(dir)
	t.region_size = 16.0
	await process_frame
	check(t.save_regions(dir) == OK, "the terrain saved its regions")
	t.queue_free()
	var path := dir.path_join(_dir_files(dir, "region_", "res")[0])
	var region := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as GADSTerrainRegion
	region.chunk_quads = 48
	ResourceSaver.save(region, path)
	var l := make_terrain()
	root.add_child(l)
	check(not l.load_regions(dir) and l.chunk_quads == 32 and l.get_chunks().size() > 0, "a region file with chunk_quads 48 in its header is refused, the terrain unchanged")
	l.queue_free()
	await process_frame
	_clear_dir(dir)


## Every region file's bytes under [param dir], by file name.
static func _region_bytes(dir: String) -> Dictionary:
	var out := {}
	for f in _dir_files(dir, "region_", "res"):
		out[f] = FileAccess.get_file_as_bytes(dir.path_join(f))
	return out


## Audit C1: a sparse (region-file streamed) terrain holds only its resident regions, so every edit
## refuses (an error, nothing changed) instead of materialising the unloaded regions as flat ground;
## save_regions() writes nothing back to its own directory and refuses another one. The region files
## stay byte-identical, the store keeps only the resident tiles, and heights near the camera are
## unchanged. (The errors are expected: run_all.py allows "refused on a sparse" for this suite.)
func test_sparse_edit_refused() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	var dir := "user://gads_sparse_edit"
	var other := "user://gads_sparse_edit_other"
	_clear_dir(dir)
	_clear_dir(other)
	var nx := 257
	var src := GADSTerrain3D.new()
	src.name = "SparseEditSrc"
	src.heightmap = ImageTexture.create_from_image(_ramp_height(nx))
	src.splatmap = ImageTexture.create_from_image(_gradient_splat(nx))
	src.size = Vector2(128, 128)
	src.height_scale = 20.0
	src.vertex_spacing = 0.5
	src.chunk_quads = 32
	src.detail_field = false
	src.layers = [grass, rock] as Array[ShaderMaterial]
	src.region_size = 32.0
	root.add_child(src)
	check(src.save_regions(dir) == OK and _dir_files(dir, "region_", "res").size() == 16, "the source saved 16 region files")
	src.queue_free()
	var before := _region_bytes(dir)
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-56, 20, -56)
	var t := GADSTerrain3D.new()
	t.name = "SparseEdit"
	t.height_scale = 20.0
	t.vertex_spacing = 0.5
	t.chunk_quads = 32
	t.stream_radius = 20.0
	t.detail_field = false
	t.layers = [grass, rock] as Array[ShaderMaterial]
	holder.add_child(t)
	t.stream_camera = t.get_path_to(cam)
	check(t.load_regions(dir) and t._sparse_active(), "the streaming terrain loaded the region files sparsely")
	await _settle(t)
	var resident: Array = t.get_resident_regions()
	resident.sort()
	var probe := Vector3(-50, 0, -50)
	var h0 := t.get_height(probe)
	var w0 := t.get_layer_weights(probe)
	check(resident.size() > 0 and resident.size() < 16 and not is_nan(h0), "only some regions are resident (%d of 16)" % resident.size())
	var tex := ImageTexture.create_from_image(Image.create(nx, nx, false, Image.FORMAT_RF))
	var refused := [
		["sculpt", t.sculpt(probe, 4.0, GADSSculpt.Mode.RAISE, 2.0)],
		["paint_splatmap", t.paint_splatmap(probe, 4.0, 1)],
		["flatten_path", t.flatten_path(PackedVector3Array([probe, probe + Vector3(8, 0, 0)]), 3.0)],
		["cut_holes", t.cut_holes(probe, 3.0)],
		["paint_colour", t.paint_colour(probe, 4.0, Color.RED)],
		["paint_wetness", t.paint_wetness(probe, 4.0, 1.0)],
		["erode", t.erode({"droplets": 100, "thermal_iterations": 1})],
		["apply_heights", t.apply_heights(tex.get_image())],
		["generate_heights", t.generate_heights("noise")],
	]
	for r: Array in refused:
		check(r[1] == Rect2i(), "%s() refused (returned an empty rect)" % r[0])
	t.make_heights_editable()
	t.make_splat_editable()
	t.make_surface_editable()
	t.make_holes_editable()
	t.set_height_region(Vector2i.ZERO, tex.get_image())
	check(t.get_height_image() == null and t.get_splat_image() == null and t.get_hole_image() == null and t.get_surface_image() == null,
		"the editable-map getters refuse (null)")
	check(t.heightmap == null and t.splatmap == null and t.holes == null and t.surfacemap == null and t._sparse_active(),
		"no whole map was materialised and the terrain is still sparse")
	var after_res: Array = t.get_resident_regions()
	after_res.sort()
	check(after_res == resident, "the store still holds only the resident tiles (%s)" % [after_res])
	check(t._src.is_empty() and t._splat.is_empty() and t._holes.is_empty(), "no whole-terrain array was allocated")
	await _settle(t)
	check(absf(t.get_height(probe) - h0) < 1e-6 and t.get_layer_weights(probe).distance_to(w0) < 1e-6, "heights and weights near the camera are unchanged")
	check(t.save_regions(dir) == OK, "save_regions() to its own directory is OK (nothing to write)")
	check(t.save_regions(other) == ERR_UNAVAILABLE and _dir_files(other, "region_", "res").is_empty(), "save_regions() elsewhere is refused and writes nothing")
	check(_region_bytes(dir) == before, "every region file is byte-identical")
	# The editor's actions (Generate, Erode, a road's Apply to Terrain) check once at their start and
	# leave without running the edit (one warning each, no undo step); so does a locked terrain.
	var ran := [false]
	GADSTerrainEdit.run(t, "Generate GADS Terrain", func() -> void: ran[0] = true)
	var road := GADSTerrainPath3D.new()
	t.add_child(road) # its terrain: the parent
	road.curve = Curve3D.new()
	road.curve.add_point(probe)
	road.curve.add_point(probe + Vector3(8, 0, 0))
	var road_rect := road.apply()
	check(t.is_sparse() and not ran[0] and road_rect == Rect2i(), "the editor's actions refuse at their start on a sparse terrain")
	road.queue_free()
	var whole := make_terrain()
	whole.name = "SparseEditLocked"
	root.add_child(whole)
	GADSTerrainEdit.set_locked(whole, true)
	GADSTerrainEdit.run(whole, "Apply GADS Road", func() -> void: ran[0] = true)
	GADSTerrainEdit.set_locked(whole, false)
	var ran_locked: bool = ran[0]
	GADSTerrainEdit.run(whole, "Apply GADS Road", func() -> void: ran[0] = true)
	check(not ran_locked and ran[0], "an edit waits while the terrain is locked (an erosion running), and runs after")
	whole.queue_free()
	# Assigning a whole hole map leaves sparse residency, as the other map setters do (audit #23).
	t.holes = ImageTexture.create_from_image(Image.create(nx, nx, false, Image.FORMAT_L8))
	check(not t._sparse, "assigning a hole map leaves sparse residency")
	holder.queue_free()
	await process_frame
	_clear_dir(dir)
	_clear_dir(other)


## Layer texture arrays (memory): VRAM-compressed sources (the demo's imported S3TC maps) stay in
## their format, slice for slice the sources' own data with their mips; half-float heights stay
## half float, 32-bit ones 32-bit; a layer at another size is resized and compressed alike; the
## terrain's material and its detail field share one array per channel, and a terrain with the same
## layers shares them too; a source texture that changes gets a new array; unused layer slots get
## no slice.
func test_layer_arrays() -> void:
	const Builder := preload("res://demo/scenes/demo_builder.gd")
	var ground := Builder.ground_material("forest_ground_04")
	var rock := Builder.ground_material("rocks_ground_05")
	var gravel := Builder.ground_material("gravel_stones")
	var src_albedo := (ground.get_shader_parameter("albedo_texture") as Texture2D).get_image()
	var src_height := (ground.get_shader_parameter("height_texture") as Texture2D).get_image()
	var mat := GADSMaterials.combine_layers([ground, rock, gravel])
	var albedo := mat.get_shader_parameter("layer_albedo") as Texture2DArray
	var height := mat.get_shader_parameter("layer_height") as Texture2DArray
	var a0 := albedo.get_layer_data(0)
	print("  sources: albedo format %d %s, height format %d; arrays: albedo %d x%d, height %d" % [src_albedo.get_format(),
		src_albedo.get_size(), src_height.get_format(), a0.get_format(), albedo.get_layers(), height.get_layer_data(0).get_format()])
	check(src_albedo.is_compressed() and a0.get_format() == src_albedo.get_format() and albedo.get_layers() == 3
		and a0.get_data() == src_albedo.get_data() and a0.has_mipmaps(),
		"compressed albedo sources keep their format; slice 0 is the source's data with its mips (3 slices)")
	check(height.get_layer_data(0).get_format() == Image.FORMAT_RH and height.get_layer_data(0).get_data() == src_height.get_data(),
		"half-float heights stay half float, bit for bit")
	var rf := Image.create(8, 8, true, Image.FORMAT_RF)
	rf.fill(Color(0.123456, 0, 0))
	var rf_arr := GADSMaterials.build_layer_array([ImageTexture.create_from_image(rf)], Image.FORMAT_RH, Color.WHITE)
	check(rf_arr.get_layer_data(0).get_format() == Image.FORMAT_RF and rf_arr.get_layer_data(0).get_pixel(3, 3).r == rf.get_pixel(3, 3).r,
		"a 32-bit float height map keeps its precision")
	# A layer at half the size: resized to the shared size and compressed in the same format.
	var small := src_albedo.duplicate() as Image
	small.decompress()
	small.resize(small.get_width() / 2, small.get_height() / 2)
	small.generate_mipmaps()
	small.compress(Image.COMPRESS_S3TC)
	var mixed := GADSMaterials.build_layer_array([ground.get_shader_parameter("albedo_texture"), ImageTexture.create_from_image(small)],
		Image.FORMAT_RGBA8, Color.WHITE)
	check(mixed.get_layer_data(1).get_format() == src_albedo.get_format() and mixed.get_layer_data(1).get_size() == src_albedo.get_size(),
		"a smaller compressed layer is resized and compressed alike (%d)" % mixed.get_layer_data(1).get_format())
	# The terrain's material and its field share the arrays; a second terrain with the same layers too.
	var t := make_terrain({"layers": [ground, rock, gravel] as Array[ShaderMaterial], "detail_field": true})
	root.add_child(t)
	var t2 := make_terrain({"layers": [ground, rock, gravel] as Array[ShaderMaterial], "detail_field": true})
	root.add_child(t2)
	await h.frames(3)
	var fm := t.get_detail_field().get_material()
	var shared := true
	for ch in ["albedo", "normal", "orm", "height"]:
		var arr: Variant = (t.get_material() as ShaderMaterial).get_shader_parameter("layer_" + ch)
		shared = shared and arr != null and arr == fm.get_shader_parameter("layer_" + ch) \
			and arr == (t2.get_material() as ShaderMaterial).get_shader_parameter("layer_" + ch)
	check(shared, "the terrain material, its detail field and another terrain with the same layers share each array")
	t.queue_free()
	t2.queue_free()
	# A changed source texture gets a new array.
	var tex := ImageTexture.create_from_image(rf)
	var first := GADSMaterials.build_layer_array([tex], Image.FORMAT_RH, Color.WHITE)
	var again := GADSMaterials.build_layer_array([tex], Image.FORMAT_RH, Color.WHITE)
	var changed := rf.duplicate() as Image
	changed.fill(Color(0.5, 0, 0))
	tex.set_image(changed)
	var after := GADSMaterials.build_layer_array([tex], Image.FORMAT_RH, Color.WHITE)
	check(first == again and after != first and is_equal_approx(after.get_layer_data(0).get_pixel(1, 1).r, 0.5),
		"the same sources give the same array; a changed source a new one")
	# Unused layer slots get no slice: one extra layer, two slices.
	var two := GADSMaterials.combine_layers([ground, rock])
	check((two.get_shader_parameter("layer_albedo") as Texture2DArray).get_layers() == 2, "one extra layer: two slices")
	# A layer defined at amount 0 (faded in at runtime) keeps its slice: raising layer_amount later
	# samples its own maps, not another layer's through a clamped index.
	var rock_albedo := rock.get_shader_parameter("albedo_texture") as Texture2D
	var faded := GADSMaterials.create_layered(GADSMaterials.Mapping.WORLD, {"albedo": ground.get_shader_parameter("albedo_texture")},
		{"height_center": 0.0}, [{"albedo": rock_albedo, "amount": 0.0}])
	faded.set_shader_parameter("layer_amount", PackedFloat32Array([1.0, 0.0, 0.0]))
	var faded_arr := faded.get_shader_parameter("layer_albedo") as Texture2DArray
	check(faded_arr.get_layers() == 2 and faded_arr.get_layer_data(1).get_data() == rock_albedo.get_image().get_data(),
		"a layer at amount 0 keeps its slice, its own maps, for when its amount is raised")
	await h.frames(2)


## Editing a terrain of several regions re-slices only the regions the edit touches, and the store
## still equals the edited maps split into regions (heights, the caches, splat).
func test_region_edit_sync() -> void:
	var t := make_terrain({"region_size": 16.0, "layers": [layer_material(2.0, Color(0.2, 0.6, 0.2)), layer_material(4.0, Color.GRAY)] as Array[ShaderMaterial]})
	root.add_child(t)
	await h.frames(2)
	t.make_heights_editable() # (making a map editable splits it whole, once)
	t.make_splat_editable()
	var far_before: Variant = (t._regions[Vector2i(3, 3)] as Dictionary).get("height")
	t.sculpt(t.to_global(Vector3(-28, 0, -28)), 3.0, GADSSculpt.Mode.RAISE, 1.0)
	t.paint_splatmap(t.to_global(Vector3(-28, 0, -28)), 3.0, 1)
	var same := true
	for name in ["height", "heights", "w1", "w2", "splat"]:
		var whole: Variant = t._region_coalesce(name)
		var live: Variant = {"height": t._src.get("data"), "heights": t._heights, "w1": t._w1, "w2": t._w2, "splat": t._splat.get("data")}[name]
		same = same and whole == live
	check(t.get_region_grid() == Vector2i(4, 4) and same, "after a sculpt and a splat dab the store equals the edited maps")
	check(is_same(far_before, (t._regions[Vector2i(3, 3)] as Dictionary).get("height")), "a region the edit did not touch kept its tile")
	t.queue_free()
	await h.frames(2)


## Review finding: a sparse terrain set to stream_radius = 0 must never be edited and saved from
## empty (flat) maps. With its region files it loads them whole (the documented "load with
## stream_radius = 0 to edit" workflow): the edit lands on the real heights and save_regions()
## writes it, every other region keeping its heights and splat. Without them (the files gone) it
## stays sparse: edits are refused and save_regions() writes nothing, the files byte-identical.
func test_sparse_stream_off() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	var dir := "user://gads_sparse_off"
	_clear_dir(dir)
	var nx := 257
	var src := GADSTerrain3D.new()
	src.name = "SparseEditOffSrc"
	src.heightmap = ImageTexture.create_from_image(_ramp_height(nx))
	src.splatmap = ImageTexture.create_from_image(_gradient_splat(nx))
	src.size = Vector2(128, 128)
	src.height_scale = 20.0
	src.vertex_spacing = 0.5
	src.chunk_quads = 32
	src.detail_field = false
	src.layers = [grass, rock] as Array[ShaderMaterial]
	src.region_size = 32.0
	root.add_child(src)
	check(src.save_regions(dir) == OK, "the source saved its region files")
	var probe := Vector3(-50, 0, -50)
	var far := Vector3(50, 0, 50)
	var src_probe := src.get_height(probe)
	var src_far := src.get_height(far)
	var src_far_w := src.get_layer_weights(far)
	src.queue_free()
	var before := _region_bytes(dir)
	var make := func() -> GADSTerrain3D:
		var t := GADSTerrain3D.new()
		t.name = "SparseEditOff"
		t.height_scale = 20.0
		t.vertex_spacing = 0.5
		t.chunk_quads = 32
		t.stream_radius = 20.0
		t.detail_field = false
		t.layers = [grass, rock] as Array[ShaderMaterial]
		return t
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-56, 20, -56)
	# 1. The files are there: streaming off loads them whole, edits and saves real data.
	var t: GADSTerrain3D = make.call()
	holder.add_child(t)
	t.stream_camera = t.get_path_to(cam)
	check(t.load_regions(dir) and t._sparse_active(), "loaded sparsely")
	await _settle(t)
	t.stream_radius = 0.0
	await process_frame
	check(not t._sparse and t.heightmap != null and t.splatmap != null and absf(t.get_height(far) - src_far) < 1e-4,
		"stream_radius = 0 loaded the whole maps (far height %.4f, source %.4f)" % [t.get_height(far), src_far])
	check(t.sculpt(probe, 4.0, GADSSculpt.Mode.RAISE, 2.0).has_area(), "the whole terrain can be sculpted")
	check(t.save_regions(dir) == OK, "and saved")
	t.queue_free()
	await process_frame
	var back: GADSTerrain3D = make.call()
	back.stream_radius = 0.0
	holder.add_child(back)
	check(back.load_regions(dir), "the saved files load")
	check(absf(back.get_height(probe) - (src_probe + 2.0)) < 1e-3 and absf(back.get_height(far) - src_far) < 1e-4
		and back.get_layer_weights(far).distance_to(src_far_w) < 1e-4,
		"the files hold the edit (%.3f m raised) and the far region's real heights and splat (not flat)" % (back.get_height(probe) - src_probe))
	back.queue_free()
	await process_frame
	# 1b. Set to 0 while out of the tree: it loads whole when it enters again, not flat.
	var out: GADSTerrain3D = make.call()
	holder.add_child(out)
	out.stream_camera = out.get_path_to(cam)
	check(out.load_regions(dir) and out._sparse_active(), "loaded sparsely (out-of-tree case)")
	await _settle(out)
	holder.remove_child(out)
	out.stream_radius = 0.0
	holder.add_child(out)
	await process_frame
	check(not out._sparse and out.heightmap != null and absf(out.get_height(far) - src_far) < 1e-4,
		"set to 0 out of the tree, it loads the whole maps on entering (far height %.4f, source %.4f)" % [out.get_height(far), src_far])
	out.queue_free()
	await process_frame
	# 2. The files cannot be read: it stays sparse, refuses the edit and writes nothing.
	_clear_dir(dir)
	src = GADSTerrain3D.new()
	src.name = "SparseEditOffSrc"
	src.heightmap = ImageTexture.create_from_image(_ramp_height(nx))
	src.splatmap = ImageTexture.create_from_image(_gradient_splat(nx))
	src.size = Vector2(128, 128)
	src.height_scale = 20.0
	src.vertex_spacing = 0.5
	src.chunk_quads = 32
	src.detail_field = false
	src.region_size = 32.0
	root.add_child(src)
	src.save_regions(dir)
	src.queue_free()
	before = _region_bytes(dir)
	var s: GADSTerrain3D = make.call()
	holder.add_child(s)
	s.stream_camera = s.get_path_to(cam)
	check(s.load_regions(dir), "loaded sparsely again")
	await _settle(s)
	s._region_dir = "user://gads_sparse_off_missing" # the files are gone as far as the terrain knows
	s.stream_radius = 0.0
	await process_frame
	check(s._sparse and s.sculpt(probe, 4.0, GADSSculpt.Mode.RAISE, 2.0) == Rect2i(), "without its files it stays sparse and refuses the edit")
	s.save_regions(dir)
	check(_region_bytes(dir) == before, "every region file is byte-identical (never flattened)")
	holder.queue_free()
	await process_frame
	_clear_dir(dir)


## Split screen: a region-file-backed streaming terrain with a GADSManager extra camera at the far
## corner keeps the regions, chunks and collision near BOTH cameras, gives the extra camera's view
## of the detail field its own ground window, and lets that corner go once the camera is removed.
func test_streaming_cameras() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var dir := "user://gads_camera_stream"
	_clear_dir(dir)
	var nx := 257 # 128 m at 0.5 m: 8 x 8 chunks of 16 m, a 4 x 4 grid of 32 m regions
	var src := GADSTerrain3D.new()
	src.name = "CameraStreamSrc"
	src.heightmap = ImageTexture.create_from_image(_ramp_height(nx))
	src.size = Vector2(128, 128)
	src.height_scale = 20.0
	src.vertex_spacing = 0.5
	src.chunk_quads = 32
	src.detail_field = false
	src.layers = [grass] as Array[ShaderMaterial]
	src.region_size = 32.0
	root.add_child(src)
	check(src.save_regions(dir) == OK, "the source saved its region files")
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-56, 20, -56)
	var other := Camera3D.new()
	holder.add_child(other)
	other.position = Vector3(56, 20, 56)
	var gads := GADSManager.new()
	holder.add_child(gads)
	var t := GADSTerrain3D.new()
	t.name = "CameraStream"
	t.height_scale = 20.0
	t.vertex_spacing = 0.5
	t.chunk_quads = 32
	t.stream_radius = 20.0
	t.collision = true
	t.detail_field = true
	t.layers = [grass] as Array[ShaderMaterial]
	holder.add_child(t)
	t.stream_camera = t.get_path_to(cam)
	check(t.load_regions(dir), "the streaming terrain loaded the region files")
	await _settle(t)
	var one_camera: Array = t.get_resident_regions()
	check(not one_camera.has(Vector2i(3, 3)) and t.get_detail_field().get_view_cameras().is_empty(),
		"with one camera the far corner is not resident and the field has no extra views")
	gads.add_camera(other)
	# Until its own ground window is bound the view stays hidden (its material starts with the main
	# camera's window, which does not reach this corner).
	var field := t.get_detail_field()
	var hidden_until_ground := true
	var seen_view := false
	for i in 600:
		await process_frame
		var vmi := field.get_view_mesh_instance(other)
		if vmi == null:
			continue
		seen_view = true
		if field.get_view_ground(other) == null:
			hidden_until_ground = hidden_until_ground and not vmi.visible
		else:
			break
	check(seen_view and hidden_until_ground, "the extra camera's view is hidden until its own ground window is bound")
	await _settle_slow(t)
	var resident: Array = t.get_resident_regions()
	print("  resident with a camera at each corner: %s" % [resident])
	check(resident.has(Vector2i(0, 0)) and resident.has(Vector2i(3, 3)), "regions near both cameras are resident")
	var built := _chunk_keys(t)
	var expected := _chunks_within(t, Vector2(-56, -56), 20.0)
	for k in _chunks_within(t, Vector2(56, 56), 20.0):
		if not expected.has(k):
			expected.append(k)
	expected.sort()
	check(built == expected, "exactly the chunks within the radius of either camera are built (%d)" % built.size())
	check(t._shapes.has(Vector2i(0, 0)) and t._shapes.has(Vector2i(7, 7)), "with collision near both cameras")
	var main_bake := field.ground_bake
	var view_bake := field.get_view_ground(other)
	check(field.get_view_cameras() == ([other] as Array[Camera3D]), "the detail field has a view for the extra camera")
	check(main_bake != null and main_bake.get_rect().has_point(Vector2(-56, -56)) and not main_bake.get_rect().has_point(Vector2(56, 56)),
		"the field's own ground window stays around the main camera")
	check(view_bake != null and view_bake.get_rect().has_point(Vector2(56, 56)), "the extra camera's view has its own ground window around it (%s)"
		% (view_bake.get_rect() if view_bake != null else "none"))
	check(field.get_view_mesh_instance(other) != null and field.get_view_mesh_instance(other).visible, "and then shows")
	if view_bake != null:
		var hv: float = view_bake.sample(Vector2(56.25, 55.75))["height"]
		var ht := t.get_height(Vector3(56.25, 0, 55.75))
		check(absf(hv - ht) < 0.01, "built from the resident region tiles: its ground is the terrain's there (%.4f vs %.4f m)" % [hv, ht])
	var vm := field.get_view_material(other)
	check(vm != null and vm.get_shader_parameter("ground_data") != field.get_material().get_shader_parameter("ground_data"),
		"and its material samples that window")
	var p := Vector3(55.3, 0, 54.1)
	await physics_frame
	await physics_frame
	var hit := t.get_world_3d().direct_space_state.intersect_ray(PhysicsRayQueryParameters3D.create(p + Vector3(0, 50, 0), p - Vector3(0, 50, 0)))
	check(not hit.is_empty() and absf((hit["position"] as Vector3).y - t.get_height(p)) < 0.005, "rays hit the ground near the extra camera")
	gads.remove_camera(other)
	await _settle_slow(t)
	var after: Array = t.get_resident_regions()
	check(not after.has(Vector2i(3, 3)) and not _chunk_keys(t).has(Vector2i(7, 7)) and field.get_view_cameras().is_empty(),
		"removing the camera lets its corner go and removes its view (%s)" % [after])
	# A registered camera freed without remove_camera() (the terrain processes before the field
	# drops its view): no errors, its view and ground window go.
	var gone := Camera3D.new()
	holder.add_child(gone)
	gone.position = Vector3(56, 20, 56)
	gads.add_camera(gone)
	await _settle_slow(t)
	var had := field.get_view_cameras().size() == 1 and t._view_windows.size() == 1
	gone.free()
	for i in 4:
		await process_frame
	check(had and field.get_view_cameras().is_empty() and t._view_windows.is_empty() and gads.extra_cameras.is_empty()
			and GADSManager.get_stream_cameras().is_empty(), "a freed extra camera's view and ground window are removed")
	holder.queue_free()
	src.queue_free()
	await process_frame
	_clear_dir(dir)


## A synthetic heightmap value 0..1 at texel (x, y) of an n x n map: smooth relief plus a gentle ramp,
## so every texel differs and the import's grid-fit resampling is exercised where it runs.
static func _import_src(x: int, y: int, n: int) -> float:
	var u := float(x) / (n - 1)
	var v := float(y) / (n - 1)
	return clampf(0.25 + 0.2 * sin(u * TAU * 2.0) * cos(v * TAU * 1.5) + 0.2 * u + 0.1 * v, 0.0, 1.0)


## Writes a w x h 16-bit unsigned RAW (little-endian, the Windows order load_height reads) whose
## texel (x, y) is [param fn](x, y) in 0..1, to [param path].
static func _write_raw16(path: String, w: int, h: int, fn: Callable) -> void:
	var bytes := PackedByteArray()
	bytes.resize(w * h * 2)
	for y in h:
		for x in w:
			bytes.encode_u16((y * w + x) * 2, int(roundf(clampf(fn.call(x, y), 0.0, 1.0) * 65535.0)))
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(bytes)
	f.close()


## Writes an n x n grayscale float EXR whose texel is [param fn](x, y) in 0..1, to [param path].
static func _write_exr(path: String, n: int, fn: Callable) -> void:
	var img := Image.create(n, n, false, Image.FORMAT_RF)
	for y in n:
		for x in n:
			img.set_pixel(x, y, Color(clampf(fn.call(x, y), 0.0, 1.0), 0, 0))
	img.save_exr(ProjectSettings.globalize_path(path), true)


## The largest difference (world metres) between [param t]'s surface and the source map [param src]
## (FORMAT_RF, the terrain's grid resolution) over a sample of interior vertices: the terrain is
## centred on its node and its grid matches the source, so vertex (gx, gz) world-samples src texel
## (gx, gz) at height [param offset] + [param scale] * value.
static func _worst_vs_source(t: GADSTerrain3D, src: Image, scale: float, offset: float) -> float:
	var n := src.get_width()
	var spacing := t.get_vertex_spacing()
	var origin := -Vector2(n - 1, n - 1) * spacing * 0.5
	var worst := 0.0
	for gz in range(0, n - 1, 3):
		for gx in range(0, n - 1, 3):
			var p := Vector3(origin.x + gx * spacing, 0.0, origin.y + gz * spacing)
			worst = maxf(worst, absf(t.get_height(p) - (offset + scale * src.get_pixel(gx, gz).r)))
	return worst


## Stage 5 region import: GADSHeightImport.import_as_regions bridges the single-file loader to the
## region system (load_height -> GADSTerrain3D.build_region_store -> save_regions). (a) A synthetic
## 16-bit .r16 and a float .exr each import into a 2 x 2 region set; loaded back into a terrain the
## heights match the source map by world position within 16-bit precision, and the files are one texel
## per vertex (so a streaming terrain loads them sparsely). (b) A heightmap split into a 2 x 2 grid of
## tiles imports into the same region set as the equivalent whole map. Temp files are cleaned up.
func test_import_regions() -> void:
	var src_dir := "user://gads_import_src"
	var dir_raw := "user://gads_import_raw_regions"
	var dir_exr := "user://gads_import_exr_regions"
	_clear_dir(src_dir)
	_clear_dir(dir_raw)
	_clear_dir(dir_exr)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(src_dir))
	# --- (a) a 65 x 65 source (grid-aligned: 64 m at 1 m, 32-quad chunks -> 65 vertices) round-trips. ---
	var n := 65
	var raw_path := src_dir.path_join("source.r16")
	var exr_path := src_dir.path_join("source.exr")
	_write_raw16(raw_path, n, n, func(x, y): return _import_src(x, y, n))
	_write_exr(exr_path, n, func(x, y): return _import_src(x, y, n))
	var params := {"size": Vector2(64, 64), "vertex_spacing": 1.0, "chunk_quads": 32,
		"region_size": 32.0, "height_scale": 50.0}
	# .r16
	var err := GADSHeightImport.import_as_regions(raw_path, dir_raw, params)
	var raw_files := _dir_files(dir_raw, "region_", "res")
	check(err == OK and raw_files.size() == 4, "import_as_regions wrote a 2 x 2 region set from a .r16 (%d files, err %d)" % [raw_files.size(), err])
	var one := ResourceLoader.load(dir_raw.path_join(raw_files[0]), "", ResourceLoader.CACHE_MODE_IGNORE) as GADSTerrainRegion
	check(one != null and one.height_dims == Vector3i(65, 65, 1), "the region files are one texel per vertex (sparse-streamable): %s" % [one.height_dims if one != null else "null"])
	one = null
	var raw_src := GADSHeightImport.load_height(raw_path) # what the file decodes to: the source map
	# Region files store normalized 0..1 heights; height_scale is terrain config (not persisted), so
	# the loading terrain sets the same scale the import used.
	var tr := GADSTerrain3D.new()
	tr.detail_field = false
	tr.height_scale = 50.0
	root.add_child(tr)
	check(tr.load_regions(dir_raw) and tr.get_grid_size() == Vector2i(65, 65) and tr.get_region_grid() == Vector2i(2, 2),
		"load_regions restored a 65 x 65 grid in 2 x 2 regions (%s, %s)" % [tr.get_grid_size(), tr.get_region_grid()])
	var worst_raw := _worst_vs_source(tr, raw_src, 50.0, 0.0)
	print("  .r16 import: largest height error vs the source map %.4f mm" % (worst_raw * 1000.0))
	check(worst_raw < 50.0 / 65535.0 + 1e-4, "heights match the source .r16 within 16-bit precision")
	tr.queue_free()
	# .exr
	err = GADSHeightImport.import_as_regions(exr_path, dir_exr, params)
	check(err == OK and _dir_files(dir_exr, "region_", "res").size() == 4, "import_as_regions wrote a 2 x 2 region set from an .exr (err %d)" % err)
	var exr_src := GADSHeightImport.load_height(exr_path)
	var te := GADSTerrain3D.new()
	te.detail_field = false
	te.height_scale = 50.0
	root.add_child(te)
	check(te.load_regions(dir_exr), "load_regions restored the .exr region set")
	var worst_exr := _worst_vs_source(te, exr_src, 50.0, 0.0)
	print("  .exr import: largest height error vs the source map %.4f mm" % (worst_exr * 1000.0))
	check(worst_exr < 50.0 / 65535.0 + 1e-4, "heights match the source .exr within 16-bit precision")
	te.queue_free()
	await process_frame
	_clear_dir(src_dir)
	_clear_dir(dir_raw)
	_clear_dir(dir_exr)
	# --- (b) a pre-tiled set imports into the same region set as the equivalent whole map. ---
	var m := 128 # off-grid (grid fits to 129): exercises the resample, in both import paths identically
	var tiles_dir := "user://gads_import_tiles"
	var whole_path2 := "user://gads_import_whole.r16"
	var dir_whole := "user://gads_import_whole_regions"
	var dir_tiled := "user://gads_import_tiled_regions"
	_clear_dir(tiles_dir)
	_clear_dir(dir_whole)
	_clear_dir(dir_tiled)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(tiles_dir))
	_write_raw16(whole_path2, m, m, func(x, y): return _import_src(x, y, m))
	var half := m / 2
	for row in 2:
		for col in 2:
			var ox := col * half
			var oy := row * half
			_write_raw16(tiles_dir.path_join("tile_%d_%d.r16" % [col, row]), half, half,
				func(x, y): return _import_src(ox + x, oy + y, m))
	var p := {"size": Vector2(128, 128), "vertex_spacing": 1.0, "chunk_quads": 32, "region_size": 64.0, "height_scale": 40.0}
	check(GADSHeightImport.import_as_regions(whole_path2, dir_whole, p) == OK, "the whole heightmap imports")
	check(GADSHeightImport.import_tiles_as_regions(tiles_dir, dir_tiled, p) == OK, "the tiled set imports (assembled from 2 x 2 tiles)")
	check(_dir_files(dir_whole, "region_", "res").size() == _dir_files(dir_tiled, "region_", "res").size(),
		"the two imports wrote the same number of region files (%d)" % _dir_files(dir_whole, "region_", "res").size())
	var tw := GADSTerrain3D.new()
	tw.detail_field = false
	root.add_child(tw)
	tw.load_regions(dir_whole)
	var tt := GADSTerrain3D.new()
	tt.detail_field = false
	root.add_child(tt)
	tt.load_regions(dir_tiled)
	var a: PackedFloat32Array = tw._region_coalesce("height")
	var b: PackedFloat32Array = tt._region_coalesce("height")
	var same := a.size() == b.size() and a.size() == 129 * 129
	var worst := 0.0
	for i in mini(a.size(), b.size()):
		worst = maxf(worst, absf(a[i] - b[i]))
	check(same and worst == 0.0, "a pre-tiled set imports into the same region set as the whole map (%d texels, worst %f)" % [a.size(), worst])
	tw.queue_free()
	tt.queue_free()
	await process_frame
	_clear_dir(tiles_dir)
	_clear_dir(dir_whole)
	_clear_dir(dir_tiled)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(whole_path2))


func test_lods() -> void:
	var t := make_terrain()
	root.add_child(t)
	var chunk := t.get_chunks()[5]
	var surface := RenderingServer.mesh_get_surface(chunk.mesh.get_rid(), 0)
	var lods: Array = surface.get("lods", [])
	var base := (chunk.mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
	var vertex_count := (chunk.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var index_bytes := 2 if vertex_count <= 65535 else 4
	var counts: Array[int] = []
	var keys: Array[float] = []
	for lod: Dictionary in lods:
		keys.append(lod["edge_length"])
		counts.append((lod["index_data"] as PackedByteArray).size() / (3 * index_bytes))
	print("  %d triangles, LODs %s, keys %s m" % [base, counts, keys])
	check(lods.size() == 4, "a 32-quad chunk with 5 levels has 4 LODs")
	var halving := true
	var increasing := true
	for k in counts.size():
		var grid := 2 * (32 >> (k + 1)) * (32 >> (k + 1))
		var skirts := 2 * 4 * (32 >> (k + 1))
		halving = halving and counts[k] == grid + skirts
		increasing = increasing and (k == 0 or keys[k] > keys[k - 1])
	check(base == 2 * 32 * 32 + 2 * 4 * 32 and halving, "each LOD halves the quads per side (skirts included)")
	check(increasing, "LOD keys increase")
	# A key is the LOD's height error (m): check it against the heights.
	var arrays := chunk.mesh.surface_get_arrays(0)
	var v: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var key_ok := true
	for k in lods.size():
		var s := 2 << k
		var worst := 0.0
		for z in 33:
			for x in 33:
				var x0 := mini((x / s) * s, 32 - s)
				var z0 := mini((z / s) * s, 32 - s)
				var fx := float(x - x0) / s
				var fz := float(z - z0) / s
				var h00 := v[z0 * 33 + x0].y
				var h10 := v[z0 * 33 + x0 + s].y
				var h01 := v[(z0 + s) * 33 + x0].y
				var h11 := v[(z0 + s) * 33 + x0 + s].y
				var hc := h00 + fx * (h10 - h00) + fz * (h01 - h00) if fx + fz <= 1.0 else h11 + (1.0 - fx) * (h01 - h11) + (1.0 - fz) * (h10 - h11)
				worst = maxf(worst, absf(v[z * 33 + x].y - hc))
		key_ok = key_ok and absf(worst - keys[k]) < 1e-4 + 1e-5 * k
	check(key_ok, "each key is its LOD's largest height error")
	# Skirts: each chunk's hang deeper than the widest gap two LODs can leave on its -Z border (the
	# neighbour there interpolates the same border heights at its own LOD).
	var covered := true
	var tightest := INF
	for c: MeshInstance3D in t.get_chunks():
		var cv: PackedVector3Array = c.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
		var skirt_depth := INF
		for r in 32: # the first ring side is the -Z border, x = 0..31
			skirt_depth = minf(skirt_depth, cv[r].y - cv[33 * 33 + r].y)
		var widest_gap := 0.0
		for sa in [1, 2, 4, 8, 16]:
			for sb in [1, 2, 4, 8, 16]:
				for x in 33:
					widest_gap = maxf(widest_gap, absf(_edge_interp(cv, x, sa) - _edge_interp(cv, x, sb)))
		covered = covered and skirt_depth >= widest_gap
		tightest = minf(tightest, skirt_depth - widest_gap)
	print("  smallest margin of a skirt over the widest gap on its border %.3f m" % tightest)
	check(covered, "skirts are deeper than any gap between LODs")
	t.queue_free()
	await process_frame


## Height along a chunk's -Z border at x, interpolated at stride s.
static func _edge_interp(v: PackedVector3Array, x: int, s: int) -> float:
	var x0 := mini((x / s) * s, 32 - s)
	return lerpf(v[x0].y, v[x0 + s].y, float(x - x0) / s)


func test_layers() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	var snow := layer_material(1.0, Color(1, 1, 1))
	var t := make_terrain({"layers": [grass, rock, snow] as Array[ShaderMaterial], "slope_range": Vector2(30, 40), "height_band": Vector2(25, 27)})
	root.add_child(t)
	# The ridge's flank (u 0.55..0.62 rises 0.4 * 40 m over 4.5 m) is steep; low ground is flat-ish.
	var steep := Vector3(-32.0 + 0.585 * 64.0, 0, 0)
	var steep_n := t.get_normal(steep)
	var w_steep := t.get_layer_weights(steep)
	print("  ridge flank %.0f deg: weights %s" % [rad_to_deg(acos(steep_n.y)), w_steep])
	check(w_steep.x > 0.9, "rock (layer 2) covers the steep flank")
	var low := Vector3.ZERO
	var best := INF
	for z in range(0, 129, 4):
		for x in range(0, 60, 4):
			var p := Vector3(-32.0 + x * 0.5, 0, -32.0 + z * 0.5)
			var y := t.get_height(p)
			if y < best and t.get_normal(p).y > 0.97:
				best = y
				low = p
	check(t.get_layer_weights(low) == Vector2.ZERO, "a low, gentle spot is the first layer only (%.1f m)" % best)
	var high := Vector3.ZERO
	best = -INF
	for z in range(0, 129, 4):
		for x in range(0, 129, 4):
			var p := Vector3(-32.0 + x * 0.5, 0, -32.0 + z * 0.5)
			if t.get_height(p) > best:
				best = t.get_height(p)
				high = p
	check(t.get_layer_weights(high).y > 0.99, "snow (layer 3) covers the peak (%.1f m)" % best)
	var mat := t.get_material() as ShaderMaterial
	var info := GADSMaterials.parse(mat.shader)
	check(info.get("layered", false) and info["mapping"] == GADSMaterials.Mapping.WORLD, "the layers combine into a layered world material")
	check(mat.get_shader_parameter("layer_albedo") is Texture2DArray and mat.get_shader_parameter("layer_height") is Texture2DArray,
		"the layers are packed into one texture array per channel")
	# The source height textures are kept as metadata for the CPU bake (the array resizes them).
	var heights: Array = mat.get_meta(&"gads_layer_heights", [])
	check(heights.size() >= 2 and heights[0] == rock.get_shader_parameter("height_texture")
		and heights[1] == snow.get_shader_parameter("height_texture"), "each layer keeps its source height texture")
	_check_main_layer_slice(mat, grass, rock, snow)
	check(is_equal_approx(GADSMaterials.get_layer_param(mat, "scale", 0), 0.5) and is_equal_approx(GADSMaterials.get_layer_param(mat, "scale", 1), 2.0),
		"each layer keeps its texture size (scale relative to the first)")
	check(GADSMaterials.get_layer_param(mat, "mask_channel", 0) == GADSMaterials.LayerMask.VERTEX_R
		and GADSMaterials.get_layer_param(mat, "mask_channel", 1) == GADSMaterials.LayerMask.VERTEX_G
		and is_equal_approx(GADSMaterials.get_layer_param(mat, "amount", 0), 1.0), "layers 2 and 3 lie where vertex colour R and G say")
	var colors: PackedColorArray = t.get_chunks()[0].mesh.surface_get_arrays(0)[Mesh.ARRAY_COLOR]
	check(colors.size() > 0, "the chunks carry the weights as vertex colours")
	# A splat map replaces the rules.
	var splat := Image.create(8, 8, false, Image.FORMAT_RGBA8)
	splat.fill(Color(0, 0, 0, 1))
	splat.fill_rect(Rect2i(0, 0, 4, 8), Color(1, 0, 0, 1))
	t.splatmap = ImageTexture.create_from_image(splat)
	t.rebuild()
	check(t.get_layer_weights(Vector3(-20, 0, 0)) == Vector2(1, 0) and t.get_layer_weights(Vector3(20, 0, 0)) == Vector2.ZERO,
		"a splat map puts the layers where it says")
	t.queue_free()
	await process_frame


## A flat-height GADS layer of one colour, so layers blend exactly where the mask crosses 0.5 (no
## height-aware shift), which lets the control-map test read a layer boundary's world x precisely.
static func flat_layer(color: Color) -> ShaderMaterial:
	var height := Image.create(4, 4, false, Image.FORMAT_RF)
	height.fill(Color(0.5, 0, 0))
	var albedo := Image.create(4, 4, false, Image.FORMAT_RGB8)
	albedo.fill(color)
	return GADSMaterials.create(GADSMaterials.Mapping.WORLD,
		{"height": ImageTexture.create_from_image(height), "albedo": ImageTexture.create_from_image(albedo)},
		{"height_m": 0.02, "height_center": 0.0, "texture_size_m": Vector2(2, 2)}, GADSMaterials.Quality.POM)


## A splat (RGBA8) of [param size], R = 1 left of world x [param boundary], G = 1 inside the world
## rect [param g_rect], over a 64 m terrain centred on the origin (texel centres on the world grid).
static func control_splat(size: int, boundary: float, g_rect := Rect2()) -> ImageTexture:
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	for j in size:
		for i in size:
			var wx := -32.0 + (i + 0.5) / size * 64.0
			var wz := -32.0 + (j + 0.5) / size * 64.0
			img.set_pixel(i, j, Color(1.0 if wx < boundary else 0.0, 1.0 if g_rect.has_point(Vector2(wx, wz)) else 0.0, 0.0, 1.0))
	return ImageTexture.create_from_image(img)


## The same boundary painted per vertex (one texel per vertex, so it goes through the chunks' vertex
## colours, not a control map): the boundary can land only at a vertex-quad midpoint.
static func vertex_splat(nx: int, boundary: float) -> ImageTexture:
	var img := Image.create(nx, nx, false, Image.FORMAT_RGBA8)
	for j in nx:
		for i in nx:
			img.set_pixel(i, j, Color(1.0 if -32.0 + i * 0.5 < boundary else 0.0, 0.0, 0.0, 1.0))
	return ImageTexture.create_from_image(img)


## An orthographic camera straight down over world [param centre] with pixels of [param pixel_m]
## (image right = +X, image down = +Z), added to the current scene.
func top_camera(scene: Node3D, centre: Vector2, pixel_m: float) -> Camera3D:
	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	cam.keep_aspect = Camera3D.KEEP_HEIGHT
	cam.size = SIZE.y * pixel_m
	cam.near = 0.1
	cam.far = 80.0
	scene.add_child(cam)
	cam.global_transform = Transform3D(Basis(Vector3(1, 0, 0), Vector3(0, 0, -1), Vector3(0, 1, 0)), Vector3(centre.x, 40.0, centre.y))
	cam.current = true
	return cam


## The world x where the rock->grass boundary (greenness = green - max(red, blue)) crosses the
## midpoint of its range along image row [param py], scanning world x in [param x0]..[param x1];
## NAN if the row shows no clear boundary. Grass reads high greenness, rock about zero.
func boundary_x(img: Image, py: int, centre: Vector2, pixel_m: float, x0: float, x1: float) -> float:
	var samples := []
	var lo := INF
	var hi := -INF
	for px in SIZE.x:
		var wx := centre.x + (px + 0.5 - SIZE.x * 0.5) * pixel_m
		if wx < x0 or wx > x1:
			continue
		var c := img.get_pixel(px, py)
		var g := c.g - maxf(c.r, c.b)
		samples.append([wx, g])
		lo = minf(lo, g)
		hi = maxf(hi, g)
	if hi - lo < 0.05 or samples.size() < 4:
		return NAN
	var mid := (lo + hi) * 0.5
	for i in range(1, samples.size()):
		var g0 := float(samples[i - 1][1])
		var g1 := float(samples[i][1])
		if g0 < mid and g1 >= mid:
			var t := (mid - g0) / (g1 - g0)
			return lerpf(float(samples[i - 1][0]), float(samples[i][0]), t)
	return NAN


## The per-texel control map (Stage 2): a splat finer than the vertex grid selects and blends the
## layers per fragment through GADS_CUSTOM_LAYER_MASKS, so a layer boundary lands exactly where the
## splat says (not pulled to a vertex-quad midpoint like the per-vertex vertex colours), a painted
## control texel shows the right layer, and the near-camera detail field agrees with the chunks at
## the boundary because it samples the same control map.
func test_control_map() -> void:
	var grass := flat_layer(Color(0.15, 0.6, 0.15))
	var rock := flat_layer(Color(0.5, 0.5, 0.5))
	var snow := flat_layer(Color(1.0, 1.0, 1.0))
	var bound := 0.4 # between vertices at x = 0 and x = 0.5, nearer 0.5 (its quad midpoint is 0.25)
	# --- Per-texel beats per-vertex: a 512-texel splat (control map) vs a per-vertex one. ---
	var s := h.new_lit_scene(Color(1, 1, 1))
	h.add_sun(90.0, 0.0, false)
	var ctrl := make_terrain({"layers": [grass, rock, snow] as Array[ShaderMaterial], "height_scale": 1.0})
	ctrl.splatmap = control_splat(512, bound, Rect2(3.0, -1.0, 1.0, 2.0)) # plus a snow patch at x 3..4
	s.add_child(ctrl)
	top_camera(s, Vector2(0, 0), 0.02)
	await h.frames(5)
	var mat := ctrl.get_material() as ShaderMaterial
	check(mat.get_shader_parameter("control_map") is Texture2D and (mat.get_shader_parameter("control_rect") as Vector4).z > 0.0,
		"a splat finer than the vertex grid binds a control map on the chunk material")
	var img := await h.capture()
	var cy := SIZE.y / 2
	var ctrl_b := boundary_x(img, cy, Vector2(0, 0), 0.02, -1.0, 1.0)
	print("  control-map boundary at x = %.3f m (authored %.2f m)" % [ctrl_b, bound])
	check(not is_nan(ctrl_b) and absf(ctrl_b - bound) < 0.08, "the control map puts the boundary where the splat says (sub-vertex)")
	# A control texel shows the layer it selects: the snow patch (x 3..4) reads white, grass beside it.
	var snow_px := int((3.5 - 0.0) / 0.02 + SIZE.x * 0.5)
	var grass_px := int((2.0 - 0.0) / 0.02 + SIZE.x * 0.5)
	var snow_c := img.get_pixel(snow_px, cy)
	var grass_c := img.get_pixel(grass_px, cy)
	print("  snow patch %s, grass beside it %s" % [snow_c, grass_c])
	check(snow_c.r > 0.8 and snow_c.b > 0.8 and grass_c.g - grass_c.r > 0.15, "a painted control texel shows the right layer (a snow patch on grass)")
	ctrl.queue_free()
	await process_frame
	# The same boundary per vertex: it collapses onto the quad midpoint (x = 0.25), not 0.4.
	var vtx := make_terrain({"layers": [grass, rock, snow] as Array[ShaderMaterial], "height_scale": 1.0})
	vtx.splatmap = vertex_splat(129, bound)
	s.add_child(vtx)
	top_camera(s, Vector2(0, 0), 0.02)
	await h.frames(5)
	var vmat := vtx.get_material() as ShaderMaterial
	check((vmat.get_shader_parameter("control_rect") as Vector4).z <= 0.0, "a per-vertex splat binds no control map (the vertex colours carry it)")
	var vimg := await h.capture()
	var vtx_b := boundary_x(vimg, cy, Vector2(0, 0), 0.02, -1.0, 1.0)
	print("  per-vertex boundary at x = %.3f m (it cannot land between the vertices at 0.0 and 0.5)" % vtx_b)
	check(not is_nan(vtx_b) and absf(vtx_b - bound) > 0.08 and absf(vtx_b - ctrl_b) > 0.08,
		"per texel beats per vertex: control lands at %.2f m (authored %.2f), the per-vertex splat at %.2f m" % [ctrl_b, bound, vtx_b])
	vtx.queue_free()
	await process_frame
	# --- Field and chunk agree: the detail field samples the same control map as the chunks. ---
	var s2 := h.new_lit_scene(Color(1, 1, 1))
	h.add_sun(90.0, 0.0, false)
	var ft := make_terrain({"layers": [grass, rock, snow] as Array[ShaderMaterial], "height_scale": 1.0, "detail_field": true})
	ft.splatmap = control_splat(512, bound)
	s2.add_child(ft)
	top_camera(s2, Vector2(0, 0), 0.02)
	await h.frames(8)
	var field := ft.get_detail_field()
	var fmat := field.get_material() if field != null else null
	check(field != null and field.visible and fmat != null and fmat.get_shader_parameter("control_map") is Texture2D
		and fmat.shader.resource_path.ends_with("_control.gdshader"),
		"the detail field is bound the same control map (and draws with its control-map variant)")
	var with_field := await h.capture()
	var field_b := boundary_x(with_field, cy, Vector2(0, 0), 0.02, -1.0, 1.0)
	field.visible = false # the chunks show in its place
	await h.frames(3)
	var without := await h.capture()
	var chunk_b := boundary_x(without, cy, Vector2(0, 0), 0.02, -1.0, 1.0)
	print("  boundary at the camera: field %.3f m, chunk %.3f m" % [field_b, chunk_b])
	check(not is_nan(field_b) and not is_nan(chunk_b) and absf(field_b - chunk_b) < 0.06 and absf(field_b - bound) < 0.08,
		"the field places the layer boundary where the chunks do (no seam)")
	ft.queue_free()
	h.clear_scene()
	await process_frame


## Stage 6 persistence: a painted surface (colour + wetness) travels through save_regions /
## load_regions byte-identical, alongside the height, splat and hole maps. Logic only (no renderer),
## so it runs headless too.
func test_surface_round_trip() -> void:
	var grass := layer_material(2.0, Color(0.5, 0.5, 0.5))
	var dir := "user://gads_surface_rt"
	_clear_dir(dir)
	var t := make_terrain({"layers": [grass] as Array[ShaderMaterial], "region_size": 16.0, "height_scale": 20.0})
	root.add_child(t)
	# Paint a colour patch in one region and a wetness patch in another (both become part of the map).
	t.paint_colour(Vector3(-22, 0, -22), 4.0, Color(0.9, 0.15, 0.2), 1.0)
	t.paint_wetness(Vector3(20, 0, 20), 4.0, 1.0, 1.0)
	t.flush_edits()
	check(t.is_surface_editable() and not t._surface.is_empty(), "painting makes an editable per-vertex surface map")
	# The painted spots carry the colour / wetness; an untouched vertex is the white, dry no-op.
	var img := t.get_surface_image()
	var painted := img.get_pixelv(_grid_of(t, Vector3(-22, 0, -22)))
	var dry := img.get_pixelv(_grid_of(t, Vector3(0, 0, 0)))
	var wet := img.get_pixelv(_grid_of(t, Vector3(20, 0, 20)))
	check(painted.r > 0.7 and painted.g < 0.35 and dry.is_equal_approx(Color(1, 1, 1, 0)) and wet.a > 0.9,
		"colour at its spot (%s), wetness in A (%.2f), white + dry elsewhere" % [painted, wet.a])
	var err := t.save_regions(dir)
	var files := _dir_files(dir, "region_", "res")
	check(err == OK and files.size() == 16, "save_regions() wrote the surface tiles into each region file (%d files, err %d)" % [files.size(), err])
	var l := make_terrain({"layers": [grass] as Array[ShaderMaterial], "region_size": 16.0, "height_scale": 20.0})
	l.heightmap = null
	l.surfacemap = null
	root.add_child(l)
	var ok := l.load_regions(dir)
	check(ok and l.is_surface_editable(), "load_regions() restored the surface map as an editable per-vertex map")
	# The coalesced surface map is byte-identical (as the height / splat / hole maps are).
	var a: PackedFloat32Array = t._region_coalesce("surface")
	var b: PackedFloat32Array = l._region_coalesce("surface")
	var same := a.size() == b.size() and a.size() == t.get_grid_size().x * t.get_grid_size().y * 4
	for i in range(0, a.size(), 29):
		same = same and absf(a[i] - b[i]) < 1e-7
	check(same, "the reloaded surface map is byte-identical (%d floats)" % a.size())
	# And the terrain binds it again after the load (so a loaded world draws its colour / wetness).
	var mat := l.get_material() as ShaderMaterial
	check(mat.get_shader_parameter("surface_paint_map") is Texture2D and (mat.get_shader_parameter("surface_paint_rect") as Vector4).z > 0.0,
		"a loaded terrain rebinds the surface map on its material")
	# A terrain that never painted binds nothing (byte-identical, the branch is a no-op).
	var plain := make_terrain({"layers": [grass] as Array[ShaderMaterial]})
	root.add_child(plain)
	await process_frame
	var pmat := plain.get_material() as ShaderMaterial
	check(pmat.get_shader_parameter("surface_paint_map") == null and (pmat.get_shader_parameter("surface_paint_rect") as Vector4).z <= 0.0,
		"an unpainted terrain binds no surface map")
	t.queue_free()
	l.queue_free()
	plain.queue_free()
	await process_frame
	_clear_dir(dir)


## The surface map's texel (grid vertex) under a world position, for get_pixelv().
func _grid_of(t: GADSTerrain3D, world: Vector3) -> Vector2i:
	var local := t.to_local(world)
	var g := (Vector2(local.x, local.z) + Vector2(t.get_extent()) * 0.5) / t.get_vertex_spacing()
	return Vector2i(roundi(g.x), roundi(g.y)).clamp(Vector2i.ZERO, t.get_grid_size() - Vector2i.ONE)


## Stage 6 render: painting a colour tints the surface there and nowhere else; painting wetness
## darkens it there; the near-camera detail field tints like the chunks on a painted spot (no seam).
func test_surface_paint() -> void:
	var grey := flat_layer(Color(0.4, 0.4, 0.4)) # a neutral base so a colour tint and a darkening show
	# Flat ambient only (no sun): wetness darkens the diffuse albedo, and with the sun's specular gone
	# (a vertical sun and a top camera would reflect it straight back, hiding the darkening) the drop
	# is visible. Colour and the field / chunk match need only the albedo, so ambient suffices.
	var s := h.new_lit_scene(Color(1, 1, 1))
	var t := make_terrain({"layers": [grey] as Array[ShaderMaterial], "height_scale": 1.0})
	s.add_child(t)
	top_camera(s, Vector2(0, 0), 0.05) # +-16 m across; world (wx, wz) -> px (320 + wx/0.05, 180 + wz/0.05)
	await h.frames(5)
	var cy := SIZE.y / 2
	var colour_px := SIZE.x / 2 - 160 # world x = -8
	var wet_px := SIZE.x / 2 + 160     # world x = +8
	var ref_px := SIZE.x / 2           # world x = 0, between the two spots, untouched
	var base := await h.capture()
	var base_colour := base.get_pixel(colour_px, cy)
	var base_wet := base.get_pixel(wet_px, cy)
	var base_ref := base.get_pixel(ref_px, cy)
	check(absf(base_colour.r - base_colour.g) < 0.03 and absf(base_wet.r - base_wet.g) < 0.03, "the unpainted ground is neutral grey")
	t.paint_colour(Vector3(-8, 0, 0), 3.0, Color(1.0, 0.0, 0.0), 1.0)
	t.paint_wetness(Vector3(8, 0, 0), 3.0, 1.0, 1.0)
	await h.frames(5)
	var mat := t.get_material() as ShaderMaterial
	check(mat.get_shader_parameter("surface_paint_map") is Texture2D and (mat.get_shader_parameter("surface_paint_rect") as Vector4).z > 0.0,
		"painting binds the surface map on the chunk material")
	var img := await h.capture()
	var painted := img.get_pixel(colour_px, cy)
	var wet := img.get_pixel(wet_px, cy)
	var ref := img.get_pixel(ref_px, cy)
	print("  colour spot %s (was %s), wetness spot lum %.3f (was %.3f), reference %s (was %s)" %
		[painted, base_colour, Harness.luminance(wet), Harness.luminance(base_wet), ref, base_ref])
	check(painted.r - maxf(painted.g, painted.b) > 0.1 and painted.g < base_colour.g - 0.05,
		"the colour brush tints the surface red at its spot")
	check(Harness.luminance(wet) < Harness.luminance(base_wet) * 0.8,
		"the wetness brush darkens the surface at its spot")
	check(absf(ref.r - base_ref.r) < 0.03 and absf(ref.g - base_ref.g) < 0.03 and absf(ref.r - ref.g) < 0.03,
		"the ground between the two spots is unchanged (the paint is local)")
	t.queue_free()
	await process_frame
	# --- Field and chunk agree: the detail field tints from the same surface map as the chunks. ---
	var s2 := h.new_lit_scene(Color(1, 1, 1))
	var ft := make_terrain({"layers": [grey] as Array[ShaderMaterial], "height_scale": 1.0, "detail_field": true})
	s2.add_child(ft)
	top_camera(s2, Vector2(0, 0), 0.02)
	await h.frames(8)
	ft.paint_colour(Vector3(0, 0, 0), 2.0, Color(1.0, 0.0, 0.0), 1.0)
	await h.frames(8)
	var field := ft.get_detail_field()
	var fmat := field.get_material() if field != null else null
	check(field != null and field.visible and fmat != null and fmat.get_shader_parameter("surface_paint_map") is Texture2D,
		"the detail field is bound the same surface map")
	var with_field := await h.capture()
	var field_c := with_field.get_pixel(SIZE.x / 2, cy)
	field.visible = false # the chunks show in its place
	await h.frames(3)
	var without := await h.capture()
	var chunk_c := without.get_pixel(SIZE.x / 2, cy)
	print("  tint at the camera: field %s, chunk %s" % [field_c, chunk_c])
	check(field_c.r - maxf(field_c.g, field_c.b) > 0.1 and chunk_c.r - maxf(chunk_c.g, chunk_c.b) > 0.1
		and absf(field_c.r - chunk_c.r) < 0.08, "the field tints the spot as the chunks do (no seam)")
	ft.queue_free()
	h.clear_scene()
	await process_frame


func test_collision() -> void:
	var t := make_terrain()
	t.position = Vector3(3, -2, 1)
	root.add_child(t)
	await physics_frame
	await physics_frame
	var space := t.get_world_3d().direct_space_state
	var worst := 0.0
	var hits := 0
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	for i in 200:
		var p := Vector3(3.0 + rng.randf_range(-31.5, 31.5), 0.0, 1.0 + rng.randf_range(-31.5, 31.5))
		var q := PhysicsRayQueryParameters3D.create(p + Vector3(0, 100, 0), p - Vector3(0, 100, 0))
		var hit := space.intersect_ray(q)
		if hit.is_empty():
			continue
		hits += 1
		worst = maxf(worst, absf((hit["position"] as Vector3).y - t.get_height(p)))
	print("  %d of 200 rays hit; largest difference %.2f mm" % [hits, worst * 1000.0])
	check(hits == 200 and worst < 0.005, "the collision shape is the drawn surface")
	t.collision = false
	await process_frame
	check(t.get_collision_body() == null, "collision can be turned off")
	t.queue_free()
	await process_frame


func test_ground_data() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	# 10 m high: most of it gentle enough for the field (steeper than 39 degrees is a step to it).
	var t := make_terrain({"layers": [grass, rock] as Array[ShaderMaterial], "slope_range": Vector2(20, 30), "height_layer": 0,
		"detail_field": true, "height_scale": 10.0})
	t.position = Vector3(0, 1, 0)
	root.add_child(t)
	var field := t.get_detail_field()
	check(field != null and field.layers.size() == 2 and field.ground_bake != null, "the detail field takes the terrain's layers and ground data")
	check(not field.get_material().shader.resource_path.ends_with("_control.gdshader"),
		"without a control map the field draws with the variant that has none (its branch cost 2.5 ms at Ultra)")
	var bake := field.ground_bake
	check(is_equal_approx(bake.texel_size, 0.25) and bake.get_size() == Vector2i(257, 257), "the ground data has half the vertex spacing (%s at %.2f m)" % [bake.get_size(), bake.texel_size])
	check(absf(bake.sample(Vector2(-32.0 + 0.5 * 7, -32.0 + 0.5 * 9))["height"] - t.get_height(Vector3(-32.0 + 0.5 * 7, 0, -32.0 + 0.5 * 9))) < 1e-3,
		"its texel centres are on the vertices")
	var worst := 0.0
	var rng := RandomNumberGenerator.new()
	rng.seed = 3
	var layer_ok := 0
	var n := 0
	for i in 400:
		var p := Vector3(rng.randf_range(-31, 31), 0, rng.randf_range(-31, 31))
		var s := bake.sample(Vector2(p.x, p.z))
		var weights: Color = s["weights"]
		if weights.r + weights.g + weights.b + weights.a < 0.999:
			continue # Not all displaced by the field there (steps: steep ground).
		n += 1
		worst = maxf(worst, absf(float(s["height"]) - t.get_height(p)))
		var w := t.get_layer_weights(p)
		var dominant := 1 if w.x >= 0.5 else 0
		if (weights.g > weights.r) == (dominant == 1) or absf(w.x - 0.5) < 0.2:
			layer_ok += 1
	print("  %d points: largest height difference %.1f mm; dominant layer right at %d" % [n, worst * 1000.0, layer_ok])
	check(n > 100 and worst < field.lift, "the field's ground is the drawn surface within its lift (%.1f mm)" % (field.lift * 1000.0))
	check(layer_ok == n, "the field shows the dominant layer")
	# The surface with its relief: the field's, above the triangles by at most a layer's depth.
	var lo := INF
	var hi := -INF
	var same := true
	for i in 200:
		var p := Vector3(rng.randf_range(-31, 31), 0, rng.randf_range(-31, 31))
		var surface := t.get_surface_height(p)
		var from_field := field.get_surface_height(p)
		same = same and (is_nan(from_field) or is_equal_approx(surface, from_field))
		var above := surface - t.get_height(p)
		lo = minf(lo, above)
		hi = maxf(hi, above)
	print("  surface with relief: %.1f to %.1f mm above the triangles" % [lo * 1000.0, hi * 1000.0])
	check(same and lo > -field.lift and hi > 0.005 and hi <= 0.06, "get_surface_height() is the detail field's relief on the terrain, the ground where it does not displace")
	t.queue_free()
	await process_frame


## Holes: cut_holes() leaves the triangles around the cut vertices out of every LOD, the collision
## and the ground data; intersect_ray() passes through (or, asked to, stops on the closed surface);
## is_hole() says where; filling them restores the surface; a hole map texture cuts the same way.
func test_holes() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var t := make_terrain({"layers": [grass] as Array[ShaderMaterial], "detail_field": true, "height_scale": 4.0})
	root.add_child(t)
	var count_tris := func() -> int:
		var n := 0
		for key: Vector2i in t._chunk_data:
			n += (t._chunk_data[key]["arrays"][Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
		return n
	var before: int = count_tris.call()
	var at := Vector3(5.0, 0.0, -3.0)
	at.y = t.get_height(at)
	var far := Vector3(-10.0, 0.0, 8.0)
	far.y = t.get_height(far)
	var rect := t.cut_holes(at, 1.5)
	await process_frame
	check(rect.has_area() and t.is_hole(at) and not t.is_hole(far), "is_hole() is true at the cut, false elsewhere")
	# No triangle of any LOD (skirts included) with its centre within 1 m of the cut.
	var inside := 0
	for key: Vector2i in t._chunk_data:
		var data: Dictionary = t._chunk_data[key]
		var verts: PackedVector3Array = data["arrays"][Mesh.ARRAY_VERTEX]
		var sets: Array = [data["arrays"][Mesh.ARRAY_INDEX]]
		sets.append_array((data["lods"] as Dictionary).values())
		for idx: PackedInt32Array in sets:
			for i in range(0, idx.size(), 3):
				var c := (verts[idx[i]] + verts[idx[i + 1]] + verts[idx[i + 2]]) / 3.0
				if Vector2(c.x - at.x, c.z - at.z).length() < 1.0:
					inside += 1
	var removed: int = before - count_tris.call()
	print("  %d of %d finest triangles cut; %d triangles of any LOD left within 1 m" % [removed, before, inside])
	check(inside == 0 and removed > 50 and removed < 400, "the chunks leave the hole's triangles out at every LOD, and only those")
	check(not t.intersect_ray(at + Vector3(0, 10, 0), Vector3.DOWN).is_finite(), "a ray passes through the hole")
	var closed := t.intersect_ray(at + Vector3(0, 10, 0), Vector3.DOWN, 1e6, false)
	check(closed.is_finite() and absf(closed.y - at.y) < 0.01, "or stops on the closed surface when asked (the brushes)")
	await physics_frame
	await physics_frame
	var space := t.get_world_3d().direct_space_state
	var through := space.intersect_ray(PhysicsRayQueryParameters3D.create(at + Vector3(0, 10, 0), at - Vector3(0, 10, 0)))
	var beside := space.intersect_ray(PhysicsRayQueryParameters3D.create(far + Vector3(0, 10, 0), far - Vector3(0, 10, 0)))
	check(through.is_empty() and not beside.is_empty(), "the collision has the hole too")
	var bake := t.get_detail_field().ground_bake
	var w_hole: Color = bake.sample(Vector2(at.x, at.z))["weights"]
	var w_far: Color = bake.sample(Vector2(far.x, far.z))["weights"]
	check(w_hole.r + w_hole.g + w_hole.b + w_hole.a < 0.01 and w_far.r + w_far.g + w_far.b + w_far.a > 0.99,
		"the detail field has no ground there (it dives under, as at the end of the ground)")
	check(t.is_holes_editable() and t.get_hole_image().get_size() == t.get_grid_size(), "the hole map is an editable map of one texel per vertex")
	t.cut_holes(at, 2.0, true)
	await process_frame
	check(not t.is_hole(at) and count_tris.call() == before, "filling closes it again")
	t.queue_free()
	# A hole map: white where the terrain is open.
	var img := Image.create(64, 64, false, Image.FORMAT_L8)
	img.fill_rect(Rect2i(28, 28, 8, 8), Color.WHITE)
	var t2 := make_terrain({"holes": ImageTexture.create_from_image(img)})
	root.add_child(t2)
	check(t2.is_hole(Vector3(0, 0, 0)) and not t2.is_hole(Vector3(10, 0, 10)), "a hole map texture cuts where it is white")
	t2.queue_free()
	await process_frame


func test_rebuild() -> void:
	var t := make_terrain()
	root.add_child(t)
	var count := [0]
	t.rebuilt.connect(func() -> void: count[0] += 1)
	var before := t.get_height(Vector3(5, 0, 5))
	t.height_scale = 20.0
	t.height_offset = 3.0
	t.vertex_spacing = 1.0
	await process_frame
	await process_frame
	check(count[0] == 1, "three changes in a frame rebuild once (%d)" % count[0])
	check(absf(t.get_height(Vector3(5, 0, 5)) - (3.0 + (before) * 0.5)) < 0.5 and t.get_grid_size() == Vector2i(65, 65),
		"the new heights and spacing apply")
	print("  rebuilt 64 m at 1 m in %.0f ms" % (t.get_build_seconds() * 1000.0))
	t.queue_free()
	await process_frame


func test_render() -> void:
	var s := h.new_lit_scene(Color(1, 1, 1))
	var t := make_terrain({"layers": [layer_material(2.0, Color(0.2, 0.6, 0.2))] as Array[ShaderMaterial]})
	s.add_child(t)
	var cam := h.add_camera(Vector3(0, 80, 0.01), Vector3.ZERO, 60.0)
	await h.frames(3)
	var img := await h.capture()
	var c := img.get_pixel(SIZE.x / 2, SIZE.y / 2)
	print("  from above: %s" % c)
	check(c.g > 0.3 and c.g > c.r, "seen from above the terrain draws (front faces wind the right way)")
	cam.look_at_from_position(Vector3(0, -30, 0.01), Vector3.ZERO)
	await h.frames(2)
	img = await h.capture()
	c = img.get_pixel(SIZE.x / 2, SIZE.y / 2)
	check(c.r < 0.01 and c.g < 0.01, "seen from below it is culled")
	# The engine picks coarser LODs far away.
	var vp := h.viewport.get_viewport_rid()
	cam.look_at_from_position(Vector3(0, 45, 20), Vector3(0, 10, 0))
	await h.frames(3)
	var near := RenderingServer.viewport_get_render_info(vp, RenderingServer.VIEWPORT_RENDER_INFO_TYPE_VISIBLE, RenderingServer.VIEWPORT_RENDER_INFO_PRIMITIVES_IN_FRAME)
	cam.look_at_from_position(Vector3(0, 400, 600), Vector3(0, 10, 0))
	cam.far = 2000.0
	await h.frames(3)
	var far := RenderingServer.viewport_get_render_info(vp, RenderingServer.VIEWPORT_RENDER_INFO_TYPE_VISIBLE, RenderingServer.VIEWPORT_RENDER_INFO_PRIMITIVES_IN_FRAME)
	print("  primitives near %d, far %d" % [near, far])
	check(far * 4 < near, "far away the engine draws coarser LODs")
	h.clear_scene()
	await process_frame


## A streamed terrain builds the chunks near the camera on worker threads, the same as the whole
## terrain's, frees those left far behind, gives each a collision shape and the detail field a
## ground window around the camera.
func test_streaming() -> void:
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-24, 30, -24)
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var t := make_terrain({"stream_radius": 20.0, "layers": [grass] as Array[ShaderMaterial], "detail_field": true, "height_scale": 10.0})
	holder.add_child(t)
	t.stream_camera = t.get_path_to(cam)
	await _settle(t)
	var expected := _chunks_within(t, Vector2(-24, -24), 20.0)
	var built := _chunk_keys(t)
	print("  %d of %d chunks built near (-24, -24): %s" % [built.size(), t.get_chunk_grid().x * t.get_chunk_grid().y, built])
	check(built == expected and built.size() < 16, "exactly the chunks within the radius are built")
	check(t.get_collision_body() != null and t.get_collision_body().get_child_count() == built.size(), "each with its own collision shape")
	# The same chunk as the whole terrain builds.
	var whole := make_terrain({"height_scale": 10.0})
	root.add_child(whole)
	var a: PackedVector3Array = t.get_chunks()[0].mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var key := Vector2i(int(String(t.get_chunks()[0].name).get_slice("_", 1)), int(String(t.get_chunks()[0].name).get_slice("_", 2)))
	var same: MeshInstance3D = null
	for c in whole.get_chunks():
		if c.name == t.get_chunks()[0].name:
			same = c
	var b: PackedVector3Array = same.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] if same != null else PackedVector3Array()
	var worst := 0.0
	for i in mini(a.size(), b.size()):
		worst = maxf(worst, a[i].distance_to(b[i]))
	check(a.size() == b.size() and worst < 1e-5, "a streamed chunk is the whole terrain's chunk %s (largest difference %.6f m)" % [key, worst])
	var p := Vector3(-22.3, 0, -25.1)
	check(absf(t.get_height(p) - whole.get_height(p)) < 1e-5, "heights are the same streamed or not")
	whole.queue_free()
	await physics_frame
	await physics_frame
	var hit := t.get_world_3d().direct_space_state.intersect_ray(PhysicsRayQueryParameters3D.create(p + Vector3(0, 50, 0), p - Vector3(0, 50, 0)))
	check(not hit.is_empty() and absf((hit["position"] as Vector3).y - t.get_height(p)) < 0.005, "the streamed collision is the surface")
	var field := t.get_detail_field()
	var bake := field.ground_bake if field != null else null
	check(bake != null and field.visible and bake.get_rect().has_point(Vector2(-24, -24)) and bake.get_rect().size.x < 64.0,
		"the detail field's ground data is a window around the camera (%s)" % (bake.get_rect() if bake != null else "none"))
	# Fly to the opposite corner: the old chunks go, new ones come, the window follows.
	var before := built
	cam.position = Vector3(24, 30, 24)
	await _settle(t)
	built = _chunk_keys(t)
	expected = _chunks_within(t, Vector2(24, 24), 20.0)
	# Old chunks stay until well beyond the radius (1.25 x radius + a chunk: no rebuilding back and
	# forth at the edge).
	var kept := _chunks_within(t, Vector2(24, 24), 20.0 * 1.25 + t.chunk_quads * t.get_vertex_spacing()).filter(func(k: Vector2i) -> bool: return before.has(k))
	for k in kept:
		if not expected.has(k):
			expected.append(k)
	expected.sort()
	check(built == expected and not built.has(Vector2i(0, 0)), "after flying across: the chunks there, the far old ones gone (%s)" % [built])
	bake = field.ground_bake
	check(bake != null and bake.get_rect().has_point(Vector2(24, 24)), "and the ground window followed")
	holder.queue_free()
	await process_frame


## As [method _settle], bounded by time (20 s) rather than frames: sparse ground windows built in
## GDScript take seconds while the frames of an empty scene fly by.
func _settle_slow(t: GADSTerrain3D) -> void:
	var stable := 0
	var last := -1
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < 20000:
		await process_frame
		var n := t.get_chunks().size()
		stable = stable + 1 if n == last and not t.is_streaming_busy() else 0
		last = n
		if stable >= 5:
			return


func _settle(t: GADSTerrain3D) -> void:
	var stable := 0
	var last := -1
	for i in 600:
		await process_frame
		var n := t.get_chunks().size()
		stable = stable + 1 if n == last and not t.is_streaming_busy() else 0
		last = n
		if stable >= 5:
			return


static func _chunk_keys(t: GADSTerrain3D) -> Array:
	var out := []
	for c in t.get_chunks():
		var parts := String(c.name).split("_")
		out.append(Vector2i(int(parts[1]), int(parts[2])))
	out.sort()
	return out


static func _chunks_within(t: GADSTerrain3D, xz: Vector2, radius: float) -> Array:
	var out := []
	var grid := t.get_chunk_grid()
	var side := t.chunk_quads * t.get_vertex_spacing()
	var origin := -t.get_extent() * 0.5
	for cz in grid.y:
		for cx in grid.x:
			var r := Rect2(origin + Vector2(cx, cz) * side, Vector2(side, side))
			if xz.distance_to(xz.clamp(r.position, r.end)) <= radius:
				out.append(Vector2i(cx, cz))
	out.sort()
	return out


## Editing: the ray query; sculpting changes the heights in the brush by its falloff and nowhere
## else, and the chunks, collision, rules and ground data follow; regions go back (undo); a
## rebuild keeps the edits; painting the splat map; a streamed terrain, also where no chunk is yet.
func test_editing() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	var t := make_terrain({"layers": [grass, rock] as Array[ShaderMaterial], "slope_range": Vector2(20, 30), "height_layer": 0,
		"detail_field": true, "height_scale": 10.0})
	root.add_child(t)
	# The ray query.
	var rng := RandomNumberGenerator.new()
	rng.seed = 11
	var worst := 0.0
	var bad := 0
	for i in 60:
		var target := Vector3(rng.randf_range(-30, 30), 0, rng.randf_range(-30, 30))
		target.y = t.get_height(target)
		var from := target + Vector3(rng.randf_range(-20, 20), 30, rng.randf_range(-20, 20))
		var hit := t.intersect_ray(from, target - from)
		if not hit.is_finite() or from.distance_to(hit) > from.distance_to(target) + 0.01 \
				or (hit - from).normalized().dot((target - from).normalized()) < 0.9999:
			bad += 1
			continue
		worst = maxf(worst, absf(hit.y - t.get_height(hit)))
	print("  60 rays: %d wrong, largest height error %.3f mm" % [bad, worst * 1000.0])
	check(bad == 0 and worst < 0.002, "intersect_ray() lands on the surface, on the ray, no farther than the point aimed at")
	check(not t.intersect_ray(Vector3(0, 50, 0), Vector3.UP).is_finite() and not t.intersect_ray(Vector3(100, 50, 0), Vector3.DOWN).is_finite(),
		"and misses rays that do not meet it")
	# Making the heightmap editable keeps every height.
	var original := t.heightmap
	var c := Vector3(-8.0, 0, 4.0) # a vertex
	var probes := [Vector3.ZERO, Vector3(1.5, 0, 0), Vector3(0, 0, 2.9), Vector3(3.5, 0, 0), Vector3(-6, 0, 3), Vector3(1.7, 0, 0)]
	var before := []
	for o: Vector3 in probes:
		before.append(t.get_height(c + o))
	var snapshot := t.get_height_image()
	var same := true
	for i in probes.size():
		same = same and absf(t.get_height(c + probes[i]) - before[i]) < 1e-5
	check(t.is_height_editable() and t.heightmap == original and snapshot.get_size() == t.get_grid_size() and same,
		"a float heightmap of one texel per vertex is edited as it is")
	# Another map is replaced by one with the same heights.
	var coarse := make_terrain({"vertex_spacing": 1.0})
	root.add_child(coarse)
	var q := Vector3(3.0, 0, -5.0)
	var hq := coarse.get_height(q)
	coarse.make_heights_editable()
	check(coarse.is_height_editable() and coarse.heightmap != original and coarse.heightmap.get_size() == Vector2(65, 65) and absf(coarse.get_height(q) - hq) < 1e-5,
		"another heightmap becomes an editable map of one texel per vertex with the same heights")
	coarse.queue_free()
	var slope_before := t.get_layer_weights(c + probes[5]).x
	var rect := t.sculpt(c, 3.0, GADSSculpt.Mode.RAISE, 2.0)
	var rise: float = t.get_height(c) - before[0]
	var half: float = t.get_height(c + probes[1]) - before[1]
	var outside: float = absf(t.get_height(c + probes[3]) - before[3]) + absf(t.get_height(c + probes[4]) - before[4])
	print("  raise 2 m: %.4f m in the middle, %.4f m at half the radius, %.6f m beyond" % [rise, half, outside])
	check(rect.has_area() and absf(rise - 2.0) < 1e-4 and absf(half - 2.0 * 0.5625) < 1e-3 and outside == 0.0,
		"raise: the strength in the middle, the falloff between, nothing beyond the radius")
	var mesh_y := NAN
	for chunk in t.get_chunks():
		var v: PackedVector3Array = chunk.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
		for p in v:
			if Vector2(p.x, p.z).is_equal_approx(Vector2(c.x, c.z)):
				mesh_y = p.y
	check(absf(mesh_y - t.get_height(c)) < 1e-4, "the chunk's vertices follow")
	check(t.get_layer_weights(c + probes[5]).x > 0.8, "the slope rule puts rock on the new flank (%.2f, was %.2f)" % [t.get_layer_weights(c + probes[5]).x, slope_before])
	await physics_frame
	await physics_frame
	var ray := t.get_world_3d().direct_space_state.intersect_ray(PhysicsRayQueryParameters3D.create(c + Vector3(0.2, 60, 0.1), c + Vector3(0.2, -60, 0.1)))
	check(not ray.is_empty() and absf((ray["position"] as Vector3).y - t.get_height(c + Vector3(0.2, 0, 0.1))) < 0.005, "the collision follows")
	await process_frame
	var field := t.get_detail_field()
	var s: Dictionary = field.ground_bake.sample(Vector2(c.x, c.z))
	check(absf(float(s["height"]) - t.get_height(c)) < 1e-3, "the detail field's ground data follows (%.4f vs %.4f)" % [float(s["height"]), t.get_height(c)])
	# A region goes back (the tool's undo); a rebuild keeps edits.
	t.set_height_region(rect.position, snapshot.get_region(rect))
	same = true
	for i in probes.size():
		same = same and absf(t.get_height(c + probes[i]) - before[i]) < 1e-5
	check(same, "set_height_region() puts the heights back")
	t.sculpt(c, 3.0, GADSSculpt.Mode.FLATTEN, 1.0, 5.0)
	check(absf(t.get_height(c) - 5.0) < 1e-4, "flatten levels to a height (%.4f)" % t.get_height(c))
	t.sculpt(c, 0.6, GADSSculpt.Mode.RAISE, 3.0)
	var spike := t.get_height(c) - 5.0
	t.sculpt(c, 2.0, GADSSculpt.Mode.SMOOTH, 1.0)
	check(t.get_height(c) - 5.0 < spike * 0.5, "smooth takes a spike down (%.2f m to %.2f m)" % [spike, t.get_height(c) - 5.0])
	var kept := t.get_height(c)
	t.flush_edits()
	t.rebuild()
	check(t.is_height_editable() and absf(t.get_height(c) - kept) < 1e-5, "a rebuild keeps the edits")
	# Painting the splat map.
	var p := Vector3(10.0, 0, -10.0)
	var far_point := Vector3(-20.0, 0, -20.0)
	var far_before := t.get_layer_weights(far_point)
	t.paint_splatmap(p, 2.0, 1, 1.0)
	check(t.is_splat_editable() and t.get_layer_weights(p).x > 0.99, "paint_splatmap() paints the layer (%.2f)" % t.get_layer_weights(p).x)
	check(t.get_layer_weights(far_point).distance_to(far_before) <= 1.0 / 255.0 + 1e-6, "the rules' weights are kept in the splat map elsewhere")
	var colour := Color()
	for chunk in t.get_chunks():
		var arrays := chunk.mesh.surface_get_arrays(0)
		var v: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		for i in v.size():
			if Vector2(v[i].x, v[i].z).is_equal_approx(Vector2(p.x, p.z)):
				colour = (arrays[Mesh.ARRAY_COLOR] as PackedColorArray)[i]
	check(colour.r > 0.99, "the chunks' vertex colours follow")
	await process_frame
	s = field.ground_bake.sample(Vector2(p.x, p.z))
	check((s["weights"] as Color).g > 0.99, "the detail field shows the painted layer")
	var painted := t.get_splat_image()
	t.paint_splatmap(p, 2.0, 0, 1.0)
	check(t.get_layer_weights(p).x < 0.01, "layer 0 paints the first layer back")
	t.set_splat_region(Vector2i.ZERO, painted)
	check(t.get_layer_weights(p).x > 0.99, "set_splat_region() puts the weights back")
	t.queue_free()
	await process_frame
	# Streaming: a built chunk and one built after the edit.
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-24, 30, -24)
	var st := make_terrain({"stream_radius": 12.0, "height_scale": 10.0})
	holder.add_child(st)
	st.stream_camera = st.get_path_to(cam)
	await _settle(st)
	var near := Vector3(-24.0, 0, -24.0)
	var far := Vector3(22.0, 0, 22.0)
	var h_near := st.get_height(near)
	var h_far := st.get_height(far)
	st.sculpt(near, 2.0, GADSSculpt.Mode.RAISE, 1.5)
	st.sculpt(far, 2.0, GADSSculpt.Mode.LOWER, 1.5)
	check(absf(st.get_height(near) - h_near - 1.5) < 1e-4 and absf(h_far - st.get_height(far) - 1.5) < 1e-4, "a streamed terrain sculpts too")
	var found_near := NAN
	for chunk in st.get_chunks():
		for v: Vector3 in chunk.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
			if Vector2(v.x, v.z).is_equal_approx(Vector2(near.x, near.z)):
				found_near = v.y
	await physics_frame
	await physics_frame
	var hit := st.get_world_3d().direct_space_state.intersect_ray(PhysicsRayQueryParameters3D.create(near + Vector3(0, 60, 0), near - Vector3(0, 60, 0)))
	check(absf(found_near - st.get_height(near)) < 1e-4 and not hit.is_empty() and absf((hit["position"] as Vector3).y - st.get_height(near)) < 0.005,
		"its built chunk and the chunk's collision follow")
	cam.position = Vector3(22, 30, 22)
	await _settle(st)
	var found_far := NAN
	for chunk in st.get_chunks():
		for v: Vector3 in chunk.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
			if Vector2(v.x, v.z).is_equal_approx(Vector2(far.x, far.z)):
				found_far = v.y
	check(absf(found_far - st.get_height(far)) < 1e-4, "a chunk built after the edit has it")
	holder.queue_free()
	await process_frame


## Erosion and generated heights on a terrain: the heights change and everything follows; a
## generated landscape spans 0..height_scale.
func test_erosion() -> void:
	if not GADSProcedural.is_available():
		check(false, "the native library is loaded")
		return
	var t := make_terrain({"height_scale": 20.0})
	root.add_child(t)
	var p := Vector3(5.3, 0, -7.1)
	var before := t.get_height(p)
	var rect := t.generate_heights("ridged", {"seed": 2, "scale": 3.0})
	var lo := INF
	var hi := -INF
	for z in range(0, 129, 4):
		for x in range(0, 129, 4):
			var h := t.get_height(Vector3(-32.0 + x * 0.5, 0, -32.0 + z * 0.5))
			lo = minf(lo, h)
			hi = maxf(hi, h)
	print("  generated: %.2f to %.2f m" % [lo, hi])
	check(rect == Rect2i(Vector2i.ZERO, t.get_grid_size()) and t.get_height(p) != before and lo >= -1e-4 and hi <= 20.0001 and hi - lo > 8.0,
		"generate_heights() makes a landscape within 0..height_scale")
	var generated := t.get_height(p)
	t.erode({"seed": 5})
	var mesh_ok := true
	for chunk in t.get_chunks():
		var v: PackedVector3Array = chunk.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
		for i in range(0, 33 * 33, 37):
			mesh_ok = mesh_ok and absf(v[i].y - t.get_height(v[i])) < 1e-4
	check(t.get_height(p) != generated and mesh_ok, "erode() changes the heights, the chunks follow")
	var exr := "user://gads_terrain_export.exr"
	var err := t.export_heightmap(exr)
	var back := Image.load_from_file(ProjectSettings.globalize_path(exr)) if err == OK else null
	var g := t.get_grid_size()
	check(back != null and back.get_size() == g and absf(back.get_pixel(64, 30).r * 20.0 - t.get_height(Vector3(-32.0 + 64 * 0.5, 0, -32.0 + 30 * 0.5))) < 0.02,
		"export_heightmap() writes the heights as an EXR of one texel per vertex")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(exr))
	t.queue_free()
	await process_frame


## Roads: flatten_path() puts the line's height on the band, fades back over the falloff and
## leaves the rest; it paints the layer under it; GADSTerrainPath3D conforms to the ground smoothly.
func test_roads() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var gravel := layer_material(1.0, Color(0.5, 0.45, 0.4))
	var t := make_terrain({"layers": [grass, gravel] as Array[ShaderMaterial], "slope_layer": 0, "height_layer": 0, "height_scale": 10.0})
	root.add_child(t)
	var far := Vector3(0.0, 0, 6.0) # 6 m from the line: beyond width / 2 + falloff
	var fading := Vector3(4.0, 0, -6.5) # 3.5 m from the line: in the falloff
	var h_far := t.get_height(far)
	var h_fading := t.get_height(fading)
	var line := PackedVector3Array([Vector3(-20, 3, -10), Vector3(20, 5, -10)])
	var rect := t.flatten_path(line, 4.0, 3.0, 1)
	var on := [Vector3(0, 0, -10), Vector3(-10, 0, -10), Vector3(5, 0, -11.5), Vector3(-15, 0, -8.5)]
	var worst := 0.0
	for p: Vector3 in on:
		worst = maxf(worst, absf(t.get_height(p) - (4.0 + p.x / 20.0)))
	print("  on the band: largest difference from the line's height %.4f mm" % (worst * 1000.0))
	check(rect.has_area() and worst < 1e-4, "on the band the ground takes the line's height, interpolated along it")
	var line_h := 4.0 + fading.x / 20.0
	var f := t.get_height(fading)
	check(t.get_height(far) == h_far and ((f > minf(h_fading, line_h) and f < maxf(h_fading, line_h)) or absf(h_fading - line_h) < 1e-3),
		"in the falloff between the ground and the line (%.2f between %.2f and %.2f), beyond it untouched" % [f, h_fading, line_h])
	check(t.get_layer_weights(Vector3(0, 0, -10)).x > 0.99 and t.get_layer_weights(far).x < 0.01, "the layer is painted under the road, not beyond")
	t.queue_free()
	await process_frame
	# A path node that follows the hills.
	var hills := make_terrain({"height_scale": 10.0})
	root.add_child(hills)
	var path := GADSTerrainPath3D.new()
	path.curve = Curve3D.new()
	for p in [Vector3(-25, 0, -20), Vector3(0, 0, 0), Vector3(20, 0, 22)]:
		path.curve.add_point(p)
	path.width = 3.0
	path.falloff = 2.0
	path.smoothing = 10.0
	var lone := GADSTerrainPath3D.new()
	check(lone._get_configuration_warnings().size() == 2, "a path with no terrain and no curve warns about both")
	lone.free()
	hills.add_child(path)
	check(path._get_configuration_warnings().is_empty(), "a path on a terrain with a curve does not warn")
	var points := path.road_points()
	var ground_bump := 0.0
	var road_bump := 0.0
	for i in range(1, points.size() - 1):
		road_bump = maxf(road_bump, absf(points[i - 1].y - 2.0 * points[i].y + points[i + 1].y))
		ground_bump = maxf(ground_bump, absf(hills.get_height(points[i - 1]) - 2.0 * hills.get_height(points[i]) + hills.get_height(points[i + 1])))
	path.apply()
	var off := 0.0
	for i in range(0, points.size(), 7):
		off = maxf(off, absf(hills.get_height(points[i]) - points[i].y))
	print("  %d road points; bumpiness %.4f m (ground %.4f m); terrain within %.4f mm of the road" % [points.size(), road_bump, ground_bump, off * 1000.0])
	check(points.size() > 50 and road_bump < ground_bump * 0.5 and off < 0.005, "a conforming path smooths the ground's heights and the terrain takes them (between vertices within the grid's interpolation)")
	hills.queue_free()
	await process_frame


## The native chunk builder makes the same chunks as the GDScript one: a whole terrain (weights
## per vertex), a streamed one (heights sampled from the heightmap, the rules), a splat map, the
## painted weights and occluders.
func test_native_chunks() -> void:
	if not ClassDB.class_exists(GADSTerrain3D.MESHER):
		check(false, "the native library is loaded")
		return
	var splat := Image.create(40, 40, false, Image.FORMAT_RGBA8)
	for y in 40:
		for x in 40:
			splat.set_pixel(x, y, Color(float(x) / 39.0, float(y) / 39.0, 0, 1))
	var cases := [
		["whole terrain", {}],
		["streamed (sampled heights, rules)", {"stream_radius": 1.0}],
		["splat map, occluders", {"splatmap": ImageTexture.create_from_image(splat), "occluders": true}],
	]
	for c: Array in cases:
		var t := make_terrain(c[1])
		t.stream_camera = NodePath("..") # nothing streams in during the comparison
		root.add_child(t)
		if c[0] == "whole terrain":
			t.paint_layer(Vector3(-20, 0, -20), 3.0, 1)
		var worst := 0.0
		var same_indices := true
		var native_ms := 0.0
		var script_ms := 0.0
		for key in [Vector2i(0, 0), Vector2i(1, 2), Vector2i(3, 3)]:
			var t0 := Time.get_ticks_usec()
			var a: Dictionary = t.call("_chunk_arrays", key.x, key.y, 5)
			native_ms += (Time.get_ticks_usec() - t0) / 1000.0
			t0 = Time.get_ticks_usec()
			var b: Dictionary = t.call("_chunk_arrays_gd", key.x, key.y, 5)
			script_ms += (Time.get_ticks_usec() - t0) / 1000.0
			for ch in [Mesh.ARRAY_VERTEX, Mesh.ARRAY_NORMAL]:
				var va: PackedVector3Array = a["arrays"][ch]
				var vb: PackedVector3Array = b["arrays"][ch]
				same_indices = same_indices and va.size() == vb.size()
				for i in mini(va.size(), vb.size()):
					worst = maxf(worst, va[i].distance_to(vb[i]))
			var ca: PackedColorArray = a["arrays"][Mesh.ARRAY_COLOR]
			var cb: PackedColorArray = b["arrays"][Mesh.ARRAY_COLOR]
			for i in mini(ca.size(), cb.size()):
				worst = maxf(worst, maxf(absf(ca[i].r - cb[i].r), absf(ca[i].g - cb[i].g)))
			var ua: PackedVector2Array = a["arrays"][Mesh.ARRAY_TEX_UV]
			var ub: PackedVector2Array = b["arrays"][Mesh.ARRAY_TEX_UV]
			for i in mini(ua.size(), ub.size()):
				worst = maxf(worst, ua[i].distance_to(ub[i]))
			same_indices = same_indices and a["arrays"][Mesh.ARRAY_INDEX] == b["arrays"][Mesh.ARRAY_INDEX]
			var la: Dictionary = a["lods"]
			var lb: Dictionary = b["lods"]
			same_indices = same_indices and la.size() == lb.size()
			for k in mini(la.size(), lb.size()):
				worst = maxf(worst, absf(float(la.keys()[k]) - float(lb.keys()[k])))
				same_indices = same_indices and la.values()[k] == lb.values()[k]
			same_indices = same_indices and a.has("occluder") == b.has("occluder")
			if a.has("occluder") and b.has("occluder"):
				var oa: PackedVector3Array = a["occluder"]["vertices"]
				var ob: PackedVector3Array = b["occluder"]["vertices"]
				for i in mini(oa.size(), ob.size()):
					worst = maxf(worst, oa[i].distance_to(ob[i]))
				same_indices = same_indices and oa.size() == ob.size() and a["occluder"]["indices"] == b["occluder"]["indices"]
		print("  %s: largest difference %.7f; native %.1f ms, GDScript %.1f ms for 3 chunks" % [c[0], worst, native_ms, script_ms])
		check(worst < 1e-5 and same_indices, "%s: the native chunks are the GDScript ones" % c[0])
		t.queue_free()
		await process_frame


## The native grid passes give what the GDScript would: heights at every vertex, the rules' and
## the splat map's weights, the ground data's texels (heights and dominant layer) and its error.
func test_native_grid() -> void:
	if not ClassDB.class_exists(GADSTerrain3D.MESHER):
		check(false, "the native library is loaded")
		return
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var rock := layer_material(4.0, Color(0.5, 0.5, 0.5))
	var t := make_terrain({"layers": [grass, rock] as Array[ShaderMaterial], "slope_range": Vector2(20, 30), "height_scale": 10.0})
	var t0 := Time.get_ticks_usec()
	root.add_child(t)
	print("  64 m terrain built in %.0f ms" % ((Time.get_ticks_usec() - t0) / 1000.0))
	var heights: PackedFloat32Array = t.get("_heights")
	var w1: PackedFloat32Array = t.get("_w1")
	var w2: PackedFloat32Array = t.get("_w2")
	var g := t.get_grid_size()
	var worst_h := 0.0
	var worst_w := 0.0
	for z in range(0, g.y, 3):
		for x in range(0, g.x, 3):
			worst_h = maxf(worst_h, absf(heights[z * g.x + x] - float(t.call("_sample_source", x, z))))
			var w: Vector2 = t.call("_compute_weights", x, z)
			worst_w = maxf(worst_w, maxf(absf(w1[z * g.x + x] - w.x), absf(w2[z * g.x + x] - w.y)))
	check(worst_h < 1e-5 and worst_w < 1e-5, "heights and weights at the vertices are the GDScript ones (%.7f m, %.7f)" % [worst_h, worst_w])
	var texel := t.get_ground_texel()
	var part: Dictionary = ClassDB.class_call_static(GADSTerrain3D.MESHER, &"ground_arrays", t.call("_grid_state", 1), Vector2i(10, 20), Vector2i(60, 40), texel, 0.0, 2)
	var ph: PackedFloat32Array = part["heights"]
	var pc: PackedInt32Array = part["codes"]
	var origin := -t.get_extent() * 0.5
	var worst_g := 0.0
	var codes_ok := true
	for z in 40:
		for x in 60:
			var p := origin + Vector2(10 + x, 20 + z) * texel
			worst_g = maxf(worst_g, absf(ph[z * 60 + x] - float(t.call("_height_local", p))))
			var wts: Vector2 = t.call("_weights_at", ((p - origin) / t.get_vertex_spacing()).clamp(Vector2.ZERO, Vector2(g - Vector2i.ONE)))
			codes_ok = codes_ok and pc[z * 60 + x] == (2 if wts.y >= 0.5 else (1 if wts.x >= 0.5 else 0))
	check(worst_g < 1e-5 and codes_ok, "the ground data's texels are the GDScript ones (%.7f m)" % worst_g)
	var crease := 0.0
	var steep := GADSGroundBake.STEP_SLOPE * t.get_vertex_spacing()
	for z in g.y - 1:
		for x in g.x - 1:
			var h00 := heights[z * g.x + x]
			var h10 := heights[z * g.x + x + 1]
			var h01 := heights[(z + 1) * g.x + x]
			var h11 := heights[(z + 1) * g.x + x + 1]
			if maxf(maxf(absf(h10 - h00), absf(h01 - h00)), maxf(absf(h11 - h10), absf(h11 - h01))) <= steep:
				crease = maxf(crease, absf(h00 + h11 - h10 - h01))
	var native_crease: float = ClassDB.class_call_static(GADSTerrain3D.MESHER, &"ground_error", t.call("_grid_state", 1), Rect2i(Vector2i.ZERO, g - Vector2i.ONE), steep)
	check(absf(native_crease - crease) < 1e-5, "the ground data's error is the GDScript one (%.5f m)" % native_crease)
	t.queue_free()
	await process_frame


## Painting a layer at runtime: the weights, the chunks' vertex colours and the detail field's
## ground data follow; erasing and saving the painted weights work; a streamed terrain builds
## chunks with what was painted before they existed.
func test_painting() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var mud := layer_material(1.0, Color(0.4, 0.3, 0.2))
	var t := make_terrain({"layers": [grass, mud] as Array[ShaderMaterial], "slope_layer": 0, "height_layer": 0, "detail_field": true, "height_scale": 5.0})
	root.add_child(t)
	var p := Vector3(-10.0, 0, 6.0)
	check(t.get_layer_weights(p) == Vector2.ZERO, "before: the first layer only")
	t.paint_layer(p, 3.0, 1, 1.0, 0.5)
	var w := t.get_layer_weights(p)
	var edge := t.get_layer_weights(p + Vector3(2.6, 0, 0))
	var outside := t.get_layer_weights(p + Vector3(3.5, 0, 0))
	print("  weights: centre %s, near the edge %s, outside %s" % [w, edge, outside])
	check(w.is_equal_approx(Vector2(1, 0)) and edge.x > 0.0 and edge.x < 1.0 and outside == Vector2.ZERO, "the painted layer takes over in the middle and fades out at the edge")
	# The vertex colour of the chunk under p.
	var colour := Color()
	for c in t.get_chunks():
		var arrays := c.mesh.surface_get_arrays(0)
		var v: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		for i in v.size():
			if Vector2(v[i].x, v[i].z).is_equal_approx(Vector2(p.x, p.z)):
				colour = (arrays[Mesh.ARRAY_COLOR] as PackedColorArray)[i]
	check(colour.r > 0.99, "the chunk's vertex colours follow (R %.2f)" % colour.r)
	var s: Dictionary = t.get_detail_field().ground_bake.sample(Vector2(p.x, p.z))
	check((s["weights"] as Color).g > 0.99, "the detail field shows the painted layer there")
	var saved := t.get_painted_weights()
	t.paint_layer(p, 5.0, 0, 1.0, 0.0)
	check(t.get_layer_weights(p) == Vector2.ZERO, "painting layer 0 erases")
	t.set_painted_weights(saved)
	check(t.get_layer_weights(p).is_equal_approx(Vector2(1, 0)), "painted weights can be saved and given back")
	t.clear_paint()
	check(t.get_layer_weights(p) == Vector2.ZERO, "clear_paint() goes back to the rules")
	t.queue_free()
	# Streaming: paint where no chunk is yet, then fly there.
	var holder := Node3D.new()
	root.add_child(holder)
	var cam := Camera3D.new()
	holder.add_child(cam)
	cam.position = Vector3(-24, 30, -24)
	var st := make_terrain({"stream_radius": 12.0, "layers": [grass, mud] as Array[ShaderMaterial], "slope_layer": 0, "height_layer": 0, "detail_field": false})
	holder.add_child(st)
	st.stream_camera = st.get_path_to(cam)
	await _settle(st)
	var far := Vector3(20.0, 0, 20.0)
	st.paint_layer(far, 2.0, 1)
	cam.position = Vector3(20, 30, 20)
	await _settle(st)
	var found := Color()
	for c in st.get_chunks():
		var arrays := c.mesh.surface_get_arrays(0)
		var v: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		for i in v.size():
			if Vector2(v[i].x, v[i].z).is_equal_approx(Vector2(far.x, far.z)):
				found = (arrays[Mesh.ARRAY_COLOR] as PackedColorArray)[i]
	check(found.r > 0.99, "a streamed chunk built later carries what was painted there")
	holder.queue_free()
	await process_frame
	# Audit I1: painting while worker tasks (chunks, the ground window) read the painted weights never
	# changes the dictionary a task holds: paint_layer swaps in a copy, set_painted_weights and
	# clear_paint assign a new one. Stress it with the camera moving every frame.
	var holder2 := Node3D.new()
	root.add_child(holder2)
	var cam2 := Camera3D.new()
	holder2.add_child(cam2)
	cam2.position = Vector3(-24, 30, -24)
	var rt := make_terrain({"stream_radius": 12.0, "layers": [grass, mud] as Array[ShaderMaterial], "slope_layer": 0, "height_layer": 0, "detail_field": true})
	holder2.add_child(rt)
	rt.stream_camera = rt.get_path_to(cam2)
	await _settle(rt)
	rt.paint_layer(Vector3(-24, 0, -24), 2.0, 1)
	var busy_seen := 0
	var kept := true
	for i in 90:
		cam2.position = Vector3(-24 + i * 0.6, 30, -24 + i * 0.6)
		await process_frame
		var held: Dictionary = rt._paint
		var n := held.size()
		var busy := rt.is_streaming_busy()
		match i % 3:
			0: rt.paint_layer(Vector3(cam2.position.x, 0, cam2.position.z), 1.5, 2)
			1: rt.set_painted_weights(rt.get_painted_weights())
			2: rt.paint_layer(Vector3(cam2.position.x + 3, 0, cam2.position.z), 1.0, 1)
		if busy:
			busy_seen += 1
			kept = kept and held.size() == n and not is_same(held, rt._paint)
	check(busy_seen > 0 and kept, "painting while %d frames' worker tasks ran left the dictionaries they hold unchanged" % busy_seen)
	var last := Vector3(cam2.position.x - 3, 0, cam2.position.z - 3) # inside the 64 m terrain
	rt.paint_layer(last, 1.0, 1)
	await _settle(rt)
	check(rt.get_layer_weights(last).distance_to(Vector2(1, 0)) < 0.01, "the last paint stands after the tasks settle (%s at %s)" % [rt.get_layer_weights(last), last])
	rt.clear_paint()
	await _settle(rt)
	check(rt.get_layer_weights(last) == Vector2.ZERO and rt.get_painted_weights().is_empty(), "clear_paint() while streaming clears it")
	holder2.queue_free()
	await process_frame


## A navigation mesh baked from a scene with a terrain (and its detail field) follows the
## terrain, from its chunk meshes or its collision shapes; the field's lattice mesh (placed by its
## shader) adds nothing.
func test_navigation() -> void:
	var grass := layer_material(2.0, Color(0.2, 0.6, 0.2))
	var holder := Node3D.new()
	root.add_child(holder)
	var t := make_terrain({"layers": [grass] as Array[ShaderMaterial], "detail_field": true, "height_scale": 6.0})
	holder.add_child(t)
	await process_frame
	for geometry in [NavigationMesh.PARSED_GEOMETRY_MESH_INSTANCES, NavigationMesh.PARSED_GEOMETRY_STATIC_COLLIDERS]:
		var nav := NavigationMesh.new()
		nav.geometry_parsed_geometry_type = geometry
		nav.cell_size = 0.25
		nav.cell_height = 0.05
		nav.agent_max_slope = 50.0
		nav.agent_max_climb = 0.5
		nav.detail_sample_distance = 1.0
		nav.detail_sample_max_error = 0.05
		var source := NavigationMeshSourceGeometryData3D.new()
		NavigationServer3D.parse_source_geometry_data(nav, source, holder)
		NavigationServer3D.bake_from_source_geometry_data(nav, source)
		var vertices := nav.get_vertices()
		var worst := 0.0
		for v in vertices:
			worst = maxf(worst, absf(v.y - t.get_height(v)))
		var label := "meshes" if geometry == NavigationMesh.PARSED_GEOMETRY_MESH_INSTANCES else "collision"
		print("  from %s: %d vertices, %d polygons, largest height difference %.2f m" % [label, vertices.size(), nav.get_polygon_count(), worst])
		check(nav.get_polygon_count() > 50 and worst < 0.4, "a navigation mesh baked from the terrain's %s follows it" % label)
	holder.queue_free()
	await process_frame



## Occluders: one per chunk, a coarse grid that lies below the drawn surface everywhere (it never
## hides what is visible) but within a few of its errors of it (it still hides what is behind).
func test_occluders() -> void:
	var t := make_terrain({"height_scale": 10.0})
	t.occluders = true
	t.occluder_quads = 4
	root.add_child(t)
	await process_frame
	var count := 0
	var above := 0
	var worst_gap := 0.0
	var triangles := 0
	for chunk in t.get_chunks():
		var nodes := chunk.get_children(true).filter(func(n: Node) -> bool: return n is OccluderInstance3D)
		if nodes.size() != 1:
			continue
		count += 1
		var occ := (nodes[0] as OccluderInstance3D).occluder as ArrayOccluder3D
		var v := occ.vertices
		var idx := occ.indices
		triangles += idx.size() / 3
		# Points across each occluder triangle against the terrain's surface there.
		for i in range(0, idx.size(), 3):
			for k in 6:
				var a := (k % 3 + 1) / 4.0
				var b := (1.0 - a) * (0.25 + 0.5 * float(k / 3))
				var p: Vector3 = v[idx[i]] * a + v[idx[i + 1]] * b + v[idx[i + 2]] * (1.0 - a - b)
				var surface := t.get_height(t.to_global(p))
				if p.y > surface + 1e-4:
					above += 1
				worst_gap = maxf(worst_gap, surface - p.y)
	print("  %d chunks, %d occluder triangles; occluder points above the surface: %d; largest gap below it %.2f m" % [count, triangles, above, worst_gap])
	check(count == t.get_chunks().size() and triangles == count * 2 * 4 * 4, "every chunk has a 4 x 4 quad occluder")
	check(above == 0 and worst_gap < 1.5, "it lies below the drawn surface everywhere, and close to it")
	t.occluders = false
	await process_frame
	await process_frame
	var left := 0
	for chunk in t.get_chunks():
		left += chunk.get_children(true).filter(func(n: Node) -> bool: return n is OccluderInstance3D).size()
	check(left == 0, "switching them off removes them")
	t.queue_free()
	await process_frame
