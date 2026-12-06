@tool
@icon("res://addons/gads/icons/gads_mesh_instance_3d.svg")
class_name GADSMeshInstance3D
extends MeshInstance3D
## A mesh whose GADS materials' relief is real geometry: the bake displaces [member source_mesh]
## by the materials' height maps with adaptive tessellation (triangles only where the relief needs
## them), crack-free across UV seams and hard edges, with rebuilt normals and tangents, LODs and an
## optional collision shape at its own resolution.
##
## Non-destructive: [member source_mesh] is never modified. The bake is a file in
## [member cache_directory] named after the inputs' key, so the scene refers to it instead of
## embedding it, and an unchanged mesh is not baked twice. [method is_bake_stale] tells when the
## source, the materials, the settings or (world and triplanar mappings) the placement changed
## since; Bake picks the change up, Clear goes back to the source mesh.
##
## The materials stay the same: on a baked mesh they skip their parallax march, map textures where
## each vertex was before it moved, and take only the normal-map detail finer than the triangles
## (the [code]gads_baked[/code] instance parameter). Debug view Tessellation shows the refinement.
##
## With a [member geometry_range] and [member stream_bake], the bake is not part of the scene: it
## loads in the background when the camera comes near and is let go when it leaves, so a level
## with many baked props holds only the near ones' geometry.
##
## Needs the GADS native library (addons/gads/native/, ships for Linux x86_64 and ARM64,
## Windows x86_64, Android and Web; not macOS or iOS).

signal bake_started
## While a background bake runs: progress 0..1 of the main pass and its triangles so far.
signal bake_progress(progress: float, triangles: int)
signal bake_finished(ok: bool)
## A runtime (view-dependent) tessellation replaced the mesh; [param stats] as [member view_stats].
signal view_tessellated(stats: Dictionary)
## A streamed bake (see [member stream_bake]) was loaded and shows ([param loaded] true), or was
## let go and the source mesh draws with parallax (false).
signal bake_streamed(loaded: bool)

enum Quality { DRAFT, LOW, MEDIUM, HIGH, ULTRA, CUSTOM }
## How each vertex moves: AUTO along world +Y when every displaced surface is world-planar (the
## shaders' relief axis there), else along the source's smoothed normal; NORMAL along the smoothed
## normal always; AXIS along [member direction_axis] (world; terrain-like meshes).
enum Direction { AUTO, NORMAL, AXIS }

## Per preset: tolerance as a fraction of the largest relief depth (height_m) of the materials,
## and the triangle budget.
const QUALITY_PRESETS := {
	Quality.DRAFT: [0.05, 25000],
	Quality.LOW: [0.025, 75000],
	Quality.MEDIUM: [0.0125, 200000],
	Quality.HIGH: [0.006, 500000],
	Quality.ULTRA: [0.003, 1500000],
}
const BAKED_PARAMETER := &"gads_baked"
## The plain shader uniform twin of [constant BAKED_PARAMETER], set on a per-node material for the
## Compatibility (OpenGL/WebGL) renderer, which ignores instance shader parameters.
const BAKED_U_PARAMETER := &"gads_baked_u"
## The instance shader parameter numbering the clusters (the Clusters debug view).
const CLUSTER_PARAMETER := &"gads_cluster"
## Seconds between a streamed bake's distance checks.
const STREAM_INTERVAL := 0.1

## Whether [member MeshInstance3D.mesh] is the bake (else it is the source mesh). Declared before
## source_mesh so a scene sets it first when it loads.
@export_storage var baked := false

## The mesh to displace. Never modified; Clear shows it again.
@export var source_mesh: Mesh:
	set(value):
		source_mesh = value
		if not baked:
			mesh = value
		update_configuration_warnings()

@export_group("Bake")
## How closely the geometry follows the height maps, and its triangle budget.
@export var quality := Quality.MEDIUM:
	set(value):
		quality = value
		notify_property_list_changed()
## Custom quality: the largest distance (m) the geometry may be from the relief.
@export_range(0.00001, 0.05, 0.00001, "or_greater", "suffix:m") var custom_max_error := 0.0005
## Custom quality: triangle budget (the worst regions are refined first).
@export_range(1000, 5000000, 1000, "or_greater") var custom_max_triangles := 200000
## No edge is split below this many height-map texels.
@export_range(0.25, 16.0, 0.25) var min_edge_texels := 1.0
## Open edges keep their place, so meshes that tile with neighbours still meet.
@export var lock_borders := false
@export var direction := Direction.AUTO:
	set(value):
		direction = value
		notify_property_list_changed()
@export var direction_axis := Vector3.UP
## Source normals further apart than this keep a hard edge.
@export_range(0.0, 180.0, 0.1, "degrees") var hard_angle := 30.0
@export var generate_lods := true
## Curvature-aware subdivision (0..1): new vertices move this far towards the curved surface the
## source's normals describe (circular arcs between the vertices: spheres and cylinders exactly),
## and the bake refines where that curve leaves the flat triangles, so a low-poly rock or barrel
## comes out round. Hard edges stay sharp. 0: new vertices stay on the source's flat triangles.
@export_range(0.0, 1.0, 0.05) var smooth_shape := 0.0
## Splits the bake into clusters of at most this many triangles, each drawn as its own instance:
## the engine culls them and picks LODs per cluster, so a large mesh (a cliff, a facade, a terrain
## patch) is detailed only where the camera is close. 0: one mesh.
@export_range(0, 1000000, 1000, "or_greater") var cluster_triangles := 0
## Where bakes are saved (one file per key; files of earlier bakes are not deleted).
@export_dir var cache_directory := "res://gads_baked"

@export_group("Distance")
## Beyond this distance (m) the source mesh is drawn with the materials' parallax instead of the
## baked geometry, cross-faded over geometry_range_margin on either side: geometry near the camera,
## parallax further out, plain normal mapping beyond the presets' fade. 0: geometry at every
## distance. [method suggest_geometry_range] gives the distance where the relief shrinks below a
## couple of pixels. While it is set, the node uses its own visibility range.
@export_range(0.0, 1000.0, 0.1, "or_greater", "suffix:m") var geometry_range := 0.0:
	set(value):
		geometry_range = value
		_update_fallback()
		_update_stream()
@export_range(0.0, 50.0, 0.1, "or_greater", "suffix:m") var geometry_range_margin := 2.0:
	set(value):
		geometry_range_margin = value
		_update_fallback()
## Keep the bake out of the scene and load it only while the camera is near: the scene stores the
## bake's file path instead of the mesh, and while the game runs the node loads it in the
## background once the camera comes within [method get_stream_distance] of the mesh's centre
## (geometry_range + geometry_range_margin + [member stream_margin]) and lets it go (its memory
## is freed when nothing else holds it) once the camera is stream_margin beyond that. Until it is
## loaded the source mesh draws with parallax, as beyond geometry_range. For levels with many or
## large baked meshes. Needs a geometry_range and a bake saved in the cache; the collision shape
## stays loaded. In the editor the bake is always loaded.
@export var stream_bake := false:
	set(value):
		stream_bake = value
		_update_stream()
		update_configuration_warnings()
		notify_property_list_changed()
## How far before the geometry range a streamed bake starts loading, and how much further the
## camera goes before it is let go (m).
@export_range(0.0, 100.0, 0.5, "or_greater", "suffix:m") var stream_margin := 10.0

@export_group("Collision")
## A static body with this shape, made by a coarser pass of its own.
@export var collision := GADSMeshBaker.Collision.NONE:
	set(value):
		collision = value
		notify_property_list_changed()
		_update_collision()
@export_range(100, 1000000, 100, "or_greater") var collision_max_triangles := 20000
## Collision tolerance relative to the render mesh's.
@export_range(1.0, 64.0, 0.5) var collision_error_scale := 4.0
@export_flags_3d_physics var collision_layer := 1:
	set(value):
		collision_layer = value
		_update_collision()
@export_flags_3d_physics var collision_mask := 1:
	set(value):
		collision_mask = value
		_update_collision()

@export_group("Runtime")
## While the game runs, tessellate again in the background as the camera moves: dense where the
## camera looks closely, coarser with distance, so the error stays under [member pixel_error]
## pixels on screen (the quality's tolerance is the finest it goes). The editor bake, if any, shows
## until the first runtime mesh is ready; the collision shape stays the editor bake's. For meshes
## the camera gets close to and far from (terrain patches, large rocks); small props are better
## off with a fixed bake and LODs.
@export var view_dependent := false:
	set(value):
		view_dependent = value
		_update_view_processing()
		_update_stream()
## The error on screen the runtime tessellation keeps (pixels).
@export_range(0.1, 16.0, 0.1, "suffix:px") var pixel_error := 1.0
## Tessellate again once the camera moved this fraction of its distance to the mesh.
@export_range(0.01, 2.0, 0.01) var view_refresh := 0.25
## The triangle budget of a runtime tessellation.
@export_range(1000, 5000000, 1000, "or_greater") var view_max_triangles := 150000
## The camera to follow; empty = the viewport's current camera.
@export var view_camera: NodePath
## How much this mesh matters when a GADSManager shares its runtime_triangle_budget among
## view-dependent meshes (0-100; twice the priority, twice the share at the same size on screen).
@export_range(0, 100) var displacement_priority := 50

@export_group("Sculpt")
## Hand-sculpted offsets (FORMAT_RF, metres along the displacement direction) on top of the
## materials' relief, in the source mesh's own first UVs: painted with the inspector's Sculpt tool
## (or [GADSSculpt] from scripts) and added by the bake. In the editor it is saved next to the bake.
## Shapes the bake only: the parallax fallback does not show it.
@export var sculpt_map: Texture2D:
	set(value):
		sculpt_map = value
		_sculpt_info = {}
		_sculpt_image = null
		update_configuration_warnings()
## Texels per side of a new sculpt map.
@export_range(64, 4096, 64) var sculpt_resolution := 512

@export_storage var bake_key := ""
## The bake's statistics: source_triangles, triangles, vertices, max_level, budget_reached,
## max_error_left (m), error_m (the tolerance), seconds, collision_triangles, path.
@export_storage var bake_stats := {}
@export_storage var collision_shape: Shape3D

var _baker: GADSMeshBaker
var _pending := {}
var _body: StaticBody3D
var _fallback: MeshInstance3D
var _owns_visibility_range := false
## The last runtime tessellation's statistics (as bake_stats, plus view_position).
var view_stats := {}
var _view_baker: GADSMeshBaker
var _view_mesh: ArrayMesh
var _static_mesh: Mesh # what mesh was before the first runtime mesh replaced it
# Compatibility renderer only (see _apply_compat_baked): the material the user set, and a duplicate
# of it carrying gads_baked_u = 1 for the draws that show baked geometry.
var _compat_user_material: Material
var _compat_baked_material: ShaderMaterial
var _view_eye := Vector3.INF
var _view_focal := 0.0
var _view_xform := Transform3D()
var _view_images := {}
var _sculpt_image: Image # the map being painted (FORMAT_RF)
var _sculpt_info := {} # "hash", "depth" of sculpt_map
var _limit_triangles := -1 # from GADSManager's shared budget (-1: none)
var _limit_scale := 1.0 # pixel error factor from GADSManager's adaptive quality
var _cluster_nodes: Array[MeshInstance3D] = []
var _cluster_snapshot := []
var _hlod := false # the node and its clusters show while the fallback is hidden
var _stream_request := "" # the bake file loading in the background (empty: none)
var _stream_failed := "" # a bake file that did not load (not tried again)
var _stream_wait := 0.0 # seconds to the next distance check


func _ready() -> void:
	# _process polls a background bake (which may have started before the node was ready) and
	# follows the camera for the runtime tessellation.
	set_process(is_baking() or _view_running())
	# A MeshInstance3D converted to this type keeps its mesh as the source.
	if source_mesh == null and not baked and mesh != null:
		source_mesh = mesh
	elif not baked and source_mesh != null:
		mesh = source_mesh
	if baked and mesh == null and not is_streaming():
		# A streamed bake is not in the scene: it loads here when it does not stream.
		var path: String = bake_stats.get("path", "")
		if stream_bake and not path.is_empty() and ResourceLoader.exists(path):
			mesh = ResourceLoader.load(path) as ArrayMesh
	if baked and mesh == null and not is_streaming():
		push_warning("GADS: %s lost its baked mesh (%s); showing the source mesh until it is baked again." % [name, bake_stats.get("path", "?")])
		_apply_state({"baked": false})
	# A layered material saved before v1.1 carries its main maps outside its texture arrays.
	GADSMaterials.upgrade_layered_of(self)
	_apply_parameter()
	_update_collision()
	_sync_clusters()
	_update_fallback()
	_update_stream()


func _validate_property(property: Dictionary) -> void:
	match property["name"]:
		"mesh":
			# Set source_mesh instead: mesh is the bake or a mirror of the source.
			property["usage"] |= PROPERTY_USAGE_READ_ONLY
			# A streamed bake stays out of the scene: it loads from bake_stats' path.
			if _stores_bake_path():
				property["usage"] &= ~PROPERTY_USAGE_STORAGE
		"stream_margin":
			if not stream_bake:
				property["usage"] = PROPERTY_USAGE_STORAGE
		"custom_max_error", "custom_max_triangles":
			if quality != Quality.CUSTOM:
				property["usage"] = PROPERTY_USAGE_STORAGE
		"direction_axis":
			if direction != Direction.AXIS:
				property["usage"] = PROPERTY_USAGE_STORAGE
		"collision_max_triangles", "collision_error_scale", "collision_layer", "collision_mask":
			if collision == GADSMeshBaker.Collision.NONE:
				property["usage"] = PROPERTY_USAGE_STORAGE


func _get_configuration_warnings() -> PackedStringArray:
	var out := PackedStringArray()
	if not GADSMeshBaker.is_available():
		out.append("The GADS native library is not loaded on this platform: bakes use the slower GDScript tessellator (no vector displacement or runtime tessellation; see README).")
	var problem := GADSMeshBaker.check_mesh(source_mesh)
	if not problem.is_empty():
		out.append("Cannot bake: %s." % problem)
	elif _max_depth() <= 0.0:
		out.append("No surface uses a GADS material with a height map and a height_m above 0: nothing to bake.")
	elif baked and is_bake_stale():
		out.append("The source, the materials, the settings or the placement changed since the bake: bake again.")
	if stream_bake and geometry_range <= 0.0:
		out.append("stream_bake needs a geometry_range: without one the bake is loaded with the scene.")
	elif stream_bake and baked and str(bake_stats.get("path", "")).is_empty():
		out.append("stream_bake: the bake was not saved to a file (see cache_directory), so it stays in the scene.")
	return out


## The tessellation and collision settings the next bake uses (see GADSMeshBaker.setup).
func get_bake_settings() -> Dictionary:
	var tolerance := custom_max_error
	var budget := custom_max_triangles
	if quality != Quality.CUSTOM:
		tolerance = QUALITY_PRESETS[quality][0] * _max_depth()
		budget = QUALITY_PRESETS[quality][1]
	var settings := {
		"max_error": maxf(tolerance, 1e-6),
		"max_triangles": budget,
		"min_edge_texels": min_edge_texels,
		"lock_borders": lock_borders,
		"direction_mode": direction,
		"hard_angle_deg": hard_angle,
		"lods": generate_lods,
	}
	if smooth_shape > 0.0:
		settings["smooth_shape"] = smooth_shape
	if not is_equal_approx(_relief_scale(), 1.0):
		settings["relief_scale"] = _relief_scale()
	if cluster_triangles > 0:
		settings["cluster_triangles"] = cluster_triangles
	if sculpt_map != null:
		settings["sculpt"] = _sculpt_stats().get("hash", "")
	if direction == Direction.AXIS:
		settings["direction"] = direction_axis.normalized()
	if collision != GADSMeshBaker.Collision.NONE:
		settings["collision"] = collision
		settings["collision_max_triangles"] = collision_max_triangles
		settings["collision_error_scale"] = collision_error_scale
	return settings


## The key of a bake of the current inputs (the cache file name holds its start).
func compute_bake_key() -> String:
	return GADSMeshBaker.cache_key(source_mesh, _materials(), _bake_transform(), get_bake_settings())


func is_bake_stale() -> bool:
	return baked and bake_key != compute_bake_key()


func is_baking() -> bool:
	return _baker != null


## Bakes on the calling thread. [param force]: bake even when the cache has this key.
## Returns OK, ERR_UNAVAILABLE without the native library, ERR_BUSY during a background bake or
## FAILED (nothing to displace, or see the warning printed).
func bake(force := false) -> Error:
	var err := _begin(force)
	if err != OK or _baker == null:
		return err
	var ok := _baker.run()
	return OK if _complete(ok) else FAILED


## Starts a background bake; bake_progress and bake_finished follow.
func bake_async(force := false) -> Error:
	var err := _begin(force)
	if err != OK or _baker == null:
		return err
	if not _baker.start():
		_complete(false)
		return FAILED
	set_process(true)
	return OK


func cancel_bake() -> void:
	if _baker != null:
		_baker.cancel()


## Shows the source mesh again (the cached bake files stay).
func clear_bake() -> void:
	cancel_bake()
	_apply_state({"baked": false})


## The state a bake sets (for undo and redo in the editor).
func get_bake_state() -> Dictionary:
	var shown := _static_mesh if _view_mesh != null else mesh
	return {"baked": baked, "mesh": shown if baked else null, "bake_key": bake_key, "bake_stats": bake_stats.duplicate(),
		"collision_shape": collision_shape}


func set_bake_state(state: Dictionary) -> void:
	_apply_state(state)


## The bake's statistics in a few lines (the inspector shows them).
func get_bake_summary() -> String:
	if not baked:
		return "Not baked."
	var s := bake_stats
	var lines: Array[String] = []
	lines.append("%s%s triangles (source %s), %s vertices." % ["STALE, bake again. " if is_bake_stale() else "",
		_count(s.get("triangles", 0)), _count(s.get("source_triangles", 0)), _count(s.get("vertices", 0))])
	var budget := ""
	if s.get("budget_reached", false):
		budget = " Budget reached, up to %.2f mm off." % (float(s.get("max_error_left", 0.0)) * 1000.0)
	lines.append("Tolerance %.3f mm, %d levels.%s" % [float(s.get("error_m", 0.0)) * 1000.0, s.get("max_level", 0), budget])
	if s.has("collision_triangles"):
		lines.append("Collision: %s triangles." % _count(s["collision_triangles"]))
	var where: String = s.get("path", "in memory (not saved)")
	if s.get("cached", false):
		lines.append("From the cache: %s" % where)
	else:
		lines.append("Baked in %.1f s: %s" % [float(s.get("seconds", 0.0)), where])
	if _stores_bake_path() and geometry_range > 0.0:
		lines.append("Streamed: loads within %.1f m of the camera%s." % [get_stream_distance(), "" if mesh != null else " (not loaded now)"])
	return "\n".join(lines)


static func _count(n: int) -> String:
	if n >= 1000000:
		return "%.2f M" % (n / 1e6)
	if n >= 10000:
		return "%.1f k" % (n / 1e3)
	return str(n)


func _process(delta: float) -> void:
	if _baker != null:
		if _baker.is_done():
			_complete(_baker.finish())
		else:
			bake_progress.emit(_baker.get_progress(), _baker.get_triangle_count())
	if not _cluster_nodes.is_empty() and _draw_changed():
		_sync_clusters()
		_update_fallback()
	if is_streaming() or not _stream_request.is_empty():
		_stream_wait -= delta
		if _stream_wait <= 0.0 or not _stream_request.is_empty():
			_stream_wait = STREAM_INTERVAL
			update_stream()
	if _view_running():
		_update_view()
	elif _baker == null and _cluster_nodes.is_empty() and not is_streaming() and _stream_request.is_empty():
		set_process(false)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		for b: GADSMeshBaker in [_baker, _view_baker]:
			if b != null:
				b.cancel()
				b.finish()
		if not _stream_request.is_empty():
			# Every background load request is paired with a get (this one waits for the load).
			ResourceLoader.load_threaded_get(_stream_request)


func _materials() -> Array[Material]:
	return GADSMeshBaker.resolve_materials(self, source_mesh)


func _bake_transform() -> Transform3D:
	return global_transform if is_inside_tree() else transform


## The deepest relief (m) the materials give the source mesh: the main depth, a deeper layer's or
## the vector displacement's scale (0: nothing to displace).
func get_relief_depth() -> float:
	return _max_depth()


## The node's gads_relief_scale instance shader parameter (1 when unset).
func _relief_scale() -> float:
	return GADSMaterials.get_variation(self)["relief_scale"]


## Passes the node's variation ([method GADSMaterials.set_variation]) on to the nodes drawing in
## its place (the parallax fallback, the clusters). A changed relief scale makes the bake outdated
## (it is part of the key) and applies to the next runtime tessellation.
func variation_changed() -> void:
	if _fallback != null:
		GADSMaterials.copy_variation(self, _fallback)
	for mi in _cluster_nodes:
		GADSMaterials.copy_variation(self, mi)
	update_configuration_warnings()


func _set(property: StringName, _value: Variant) -> bool:
	# Set from the inspector or a scene: the engine stores it; the children follow afterwards.
	if String(property).begins_with("instance_shader_parameters/gads_") and is_inside_tree():
		variation_changed.call_deferred()
	return false


## The largest relief depth among the surfaces the bake displaces (0: none).
func _max_depth() -> float:
	var depth: float = _sculpt_stats().get("depth", 0.0)
	for m in _materials():
		var d := GADSMeshBaker.displacement_of(m)
		GADSMeshBaker.scale_relief(d, _relief_scale())
		if not d.is_empty():
			depth = maxf(depth, maxf(d["height_m"], d.get("vector_m", 0.0)))
			for layer: Dictionary in d["layers"]:
				if layer["amount"] > 0.0:
					depth = maxf(depth, layer["height_m"])
	return depth


func _cache_paths(key: String) -> Array[String]:
	var stem := source_mesh.resource_path.get_file().get_basename().get_slice("::", 0) if source_mesh != null else ""
	if stem.is_empty():
		stem = String(name).to_snake_case()
	stem = stem.validate_filename().replace(" ", "_")
	var base := cache_directory.path_join("%s_%s" % [stem, key.left(16)])
	var collision_path := ""
	if collision != GADSMeshBaker.Collision.NONE:
		collision_path = base + "_collision.res"
	return [base + ".mesh", collision_path]


## Sets up _baker, or applies a cached bake (then _baker stays null).
func _begin(force: bool) -> Error:
	if _baker != null:
		return ERR_BUSY
	_pending = {}
	if _max_depth() <= 0.0:
		push_warning("GADS: %s: no surface uses a GADS material with a height map and a height_m above 0; nothing to bake." % name)
		return FAILED
	var key := compute_bake_key()
	var paths := _cache_paths(key)
	if not force and ResourceLoader.exists(paths[0]) and (paths[1].is_empty() or ResourceLoader.exists(paths[1])):
		var cached := ResourceLoader.load(paths[0]) as ArrayMesh
		var shape := ResourceLoader.load(paths[1]) as Shape3D if not paths[1].is_empty() else null
		if cached != null and (paths[1].is_empty() or shape != null):
			var stats: Dictionary = cached.get_meta("gads_bake", {}).duplicate()
			stats["path"] = paths[0]
			stats["cached"] = true
			bake_started.emit()
			_apply_state({"baked": true, "mesh": cached, "bake_key": key, "bake_stats": stats, "collision_shape": shape})
			bake_finished.emit(true)
			return OK
	_baker = GADSMeshBaker.new()
	_baker.sculpt_image = _sculpt_for_bake()
	_baker.setup(source_mesh, _materials(), _bake_transform(), get_bake_settings())
	_pending = {"bake_key": key, "paths": paths}
	bake_started.emit()
	return OK


func _complete(ok: bool) -> bool:
	var baker := _baker
	_baker = null
	if not ok:
		if baker.error != "cancelled":
			push_warning("GADS: %s: bake failed: %s" % [name, baker.error])
		bake_finished.emit(false)
		return false
	var paths: Array[String] = _pending["paths"]
	var result := baker.mesh
	var shape := baker.collision_shape
	var stats := baker.stats.duplicate()
	if _save(result, paths[0]):
		stats["path"] = paths[0]
		if shape != null:
			_save(shape, paths[1])
	_apply_state({"baked": true, "mesh": result, "bake_key": _pending["bake_key"], "bake_stats": stats, "collision_shape": shape})
	bake_finished.emit(true)
	return true


## Saves into the cache directory and makes [param res] the resource of that path, so the scene
## refers to the file. A bake made while the game runs is not saved into res:// (read-only in an
## exported game, and a running game should not edit the project): it lives in memory only,
## unless cache_directory points elsewhere (user://).
func _save(res: Resource, path: String) -> bool:
	if path.begins_with("res://") and not Engine.is_editor_hint():
		return false
	var dir := path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)
	var err := ResourceSaver.save(res, path)
	if err != OK:
		push_warning("GADS: cannot save %s (%s); the bake is kept in the scene." % [path, error_string(err)])
		return false
	res.take_over_path(path)
	if Engine.is_editor_hint() and Engine.has_singleton("EditorInterface"):
		var fs: Object = Engine.get_singleton("EditorInterface").call("get_resource_filesystem")
		fs.call("update_file", path)
	return true


func _apply_state(state: Dictionary) -> void:
	# A runtime mesh made from the old state is dropped (the next one follows the new state).
	_cancel_view_baker()
	_drop_view_mesh()
	baked = state.get("baked", false)
	bake_key = state.get("bake_key", "") if baked else ""
	bake_stats = state.get("bake_stats", {}) if baked else {}
	collision_shape = state.get("collision_shape") if baked else null
	mesh = state.get("mesh") if baked else source_mesh
	_stream_failed = ""
	_apply_parameter()
	_update_collision()
	_sync_clusters()
	_update_fallback()
	_update_stream()
	update_configuration_warnings()
	notify_property_list_changed()


## Whether to also carry the baked flag on a material duplicate (Compatibility: no RenderingDevice).
## Older engines' Compatibility renderer ignored instance shader parameters; on Godot 4.7.2's
## desktop OpenGL [constant BAKED_PARAMETER] does reach the shader (also for mesh-surface materials,
## which the duplicate does not cover; tests/renderer_tests.gd checks that), so the duplicate is a
## safety net for material_override. WebGL 2 is not verified.
static func _instance_uniforms_unsupported() -> bool:
	return RenderingServer.get_rendering_device() == null


func _apply_parameter() -> void:
	var want_baked := baked or _view_mesh != null
	set_instance_shader_parameter(BAKED_PARAMETER, 1.0 if want_baked else null)
	# Not in the editor: a saved scene would then embed the duplicated material.
	if _instance_uniforms_unsupported() and not Engine.is_editor_hint():
		_apply_compat_baked(want_baked)


## Compatibility fallback for [method _apply_parameter]: when this node draws baked geometry, give
## it a duplicate of its material with the plain [constant BAKED_U_PARAMETER] uniform set, so the
## shader takes the baked path (no parallax march, textures at the rest position). The parallax
## fallback and the non-baked source keep the plain material. Clusters inherit material_override.
func _apply_compat_baked(want_baked: bool) -> void:
	if material_override != _compat_baked_material:
		_compat_user_material = material_override
	if want_baked and _compat_user_material is ShaderMaterial:
		if _compat_baked_material == null or _compat_baked_material.get_meta(&"gads_src", null) != _compat_user_material:
			_compat_baked_material = (_compat_user_material as ShaderMaterial).duplicate() as ShaderMaterial
			_compat_baked_material.set_shader_parameter(BAKED_U_PARAMETER, 1.0)
			_compat_baked_material.set_meta(&"gads_src", _compat_user_material)
		if material_override != _compat_baked_material:
			material_override = _compat_baked_material
	elif material_override == _compat_baked_material:
		material_override = _compat_user_material


## The material without the baked flag (the parallax fallback and source draws must march).
func _parallax_material() -> Material:
	if _instance_uniforms_unsupported() and material_override == _compat_baked_material and _compat_user_material != null:
		return _compat_user_material
	return material_override


## A static body (internal child: not saved, not in the scene tree dock) with the baked shape.
func _update_collision() -> void:
	if not is_inside_tree():
		return
	var want := baked and collision_shape != null and collision != GADSMeshBaker.Collision.NONE
	if not want:
		if _body != null:
			_body.queue_free()
			_body = null
		return
	if _body == null:
		_body = StaticBody3D.new()
		_body.name = "GADSCollision"
		var cs := CollisionShape3D.new()
		_body.add_child(cs)
		add_child(_body, false, Node.INTERNAL_MODE_BACK)
	_body.collision_layer = collision_layer
	_body.collision_mask = collision_mask
	(_body.get_child(0) as CollisionShape3D).shape = collision_shape


## The distance (m) where the deepest relief of the materials covers [param pixels] pixels on a
## screen [param screen_height] pixels high with a vertical field of view of [param fov_deg]:
## beyond it the baked geometry adds little over parallax.
func suggest_geometry_range(pixels := 2.0, screen_height := 1080.0, fov_deg := 70.0) -> float:
	var depth := _max_depth()
	if depth <= 0.0:
		return 0.0
	return depth * screen_height / (2.0 * tan(deg_to_rad(fov_deg) * 0.5) * pixels)


## The node that draws the source mesh with parallax beyond geometry_range (an internal child),
## or null.
func get_fallback() -> MeshInstance3D:
	return _fallback


## Beyond geometry_range: an internal child draws the source mesh (the materials then march, as
## gads_baked is not set on it), and the two cross-fade through their visibility ranges.
## A skinned mesh's clusters and fallback (internal children) deform with the node's skeleton.
func _share_skin(mi: MeshInstance3D) -> void:
	mi.skin = skin
	var bones := get_node_or_null(skeleton) if not skeleton.is_empty() else null
	mi.skeleton = mi.get_path_to(bones) if bones != null and mi.is_inside_tree() else NodePath()


func _update_fallback() -> void:
	if not is_inside_tree():
		return
	var want := (baked or _view_mesh != null) and geometry_range > 0.0 and source_mesh != null
	if not want:
		if _fallback != null:
			_fallback.queue_free()
			_fallback = null
		if _owns_visibility_range:
			visibility_range_end = 0.0
			visibility_range_end_margin = 0.0
			visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_DISABLED
			_owns_visibility_range = false
		_update_cluster_visibility()
		return
	if _fallback == null:
		_fallback = MeshInstance3D.new()
		_fallback.name = "GADSParallaxFallback"
		add_child(_fallback, false, Node.INTERNAL_MODE_BACK)
	_fallback.mesh = source_mesh
	_share_skin(_fallback)
	_fallback.material_override = _parallax_material()
	_fallback.material_overlay = material_overlay
	for s in get_surface_override_material_count():
		if s < _fallback.get_surface_override_material_count():
			_fallback.set_surface_override_material(s, get_surface_override_material(s))
	_fallback.cast_shadow = cast_shadow
	_fallback.layers = layers
	GADSMaterials.copy_variation(self, _fallback)
	# A streamed bake that is not loaded: the source mesh draws at every distance meanwhile.
	_fallback.visibility_range_begin = geometry_range if mesh != null else 0.0
	_fallback.visibility_range_begin_margin = geometry_range_margin
	_fallback.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
	_owns_visibility_range = true
	if _cluster_nodes.is_empty():
		visibility_range_end = geometry_range
		visibility_range_end_margin = geometry_range_margin
		visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
	else:
		# Clusters each measure the distance to their own centre: instead they all show while the
		# fallback (the whole source mesh) is hidden by its range, one distance for all (HLOD).
		visibility_range_end = 0.0
		visibility_range_end_margin = 0.0
		visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_DISABLED
	_update_cluster_visibility()


# --- Diagnostics ---------------------------------------------------------------------------------

var _diagnostics: MeshInstance3D


## [method GADSMeshDiagnostics.analyse] of the source mesh, with this node's hard edge angle.
func diagnose() -> Dictionary:
	return GADSMeshDiagnostics.analyse(source_mesh, -1.0, hard_angle)


## Draws the source mesh's open, non-manifold, UV-seam, hard and surface-border edges over it (an
## internal child, never saved), or removes them.
func set_diagnostics_visible(on: bool) -> void:
	if not on:
		if _diagnostics != null:
			_diagnostics.queue_free()
			_diagnostics = null
		return
	if _diagnostics == null:
		_diagnostics = MeshInstance3D.new()
		_diagnostics.name = "GADSDiagnostics"
		_diagnostics.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_diagnostics.material_override = GADSMeshDiagnostics.overlay_material()
		add_child(_diagnostics, false, Node.INTERNAL_MODE_BACK)
	_diagnostics.mesh = GADSMeshDiagnostics.make_overlay(diagnose())


func is_diagnostics_visible() -> bool:
	return _diagnostics != null


## The sculpt map as an image to paint on (FORMAT_RF, metres): [member sculpt_map]'s, or a flat
## one of [member sculpt_resolution] texels. Edits take effect with [method sculpt_changed].
func get_sculpt_image() -> Image:
	if _sculpt_image == null:
		var img := sculpt_map.get_image() if sculpt_map != null else null
		if img != null:
			img = img.duplicate()
			if img.is_compressed():
				img.decompress()
			img.clear_mipmaps()
			img.convert(Image.FORMAT_RF)
		_sculpt_image = img if img != null else GADSSculpt.new_image(sculpt_resolution)
	return _sculpt_image


## Stores the image [method get_sculpt_image] returned (after painting on it) as the sculpt map and
## bakes again in the background.
func sculpt_changed() -> void:
	set_sculpt_image(get_sculpt_image())


## Sets the sculpt map to [param image] (FORMAT_RF, metres; null removes it) and bakes again in the
## background. In the editor the map is saved as its own file next to the bakes, so the scene
## refers to it instead of holding it. The undo of a Sculpt tool stroke.
func set_sculpt_image(image: Image) -> void:
	if image == null:
		sculpt_map = null
	else:
		var copy := image.duplicate() as Image
		copy.convert(Image.FORMAT_RF)
		var tex := sculpt_map as ImageTexture
		if tex != null and tex.get_size() == Vector2(copy.get_size()) and tex.get_format() == Image.FORMAT_RF:
			tex.update(copy)
			_sculpt_info = {}
		else:
			tex = ImageTexture.create_from_image(copy)
			sculpt_map = tex
		_sculpt_image = copy.duplicate()
		if Engine.is_editor_hint() and is_inside_tree():
			_save_sculpt_map(tex)
	update_configuration_warnings()
	if GADSMeshBaker.is_available() and source_mesh != null and is_inside_tree() and _max_depth() > 0.0:
		bake_async(false)


func _save_sculpt_map(tex: ImageTexture) -> void:
	var stem := source_mesh.resource_path.get_file().get_basename().get_slice("::", 0) if source_mesh != null else ""
	if stem.is_empty():
		stem = String(name).to_snake_case()
	var path := tex.resource_path
	if path.is_empty() or not path.begins_with(cache_directory):
		path = cache_directory.path_join("%s_sculpt.res" % stem.validate_filename().replace(" ", "_"))
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(cache_directory))
	if ResourceSaver.save(tex, path) == OK:
		tex.take_over_path(path)


## The sculpt map's content hash (part of the bake key) and largest offset (m).
func _sculpt_stats() -> Dictionary:
	if sculpt_map == null:
		return {}
	if _sculpt_info.is_empty():
		var img := get_sculpt_image()
		var ctx := HashingContext.new()
		ctx.start(HashingContext.HASH_SHA256)
		ctx.update(img.get_data())
		var depth := 0.0
		for v in img.get_data().to_float32_array():
			depth = maxf(depth, absf(v))
		_sculpt_info = {"hash": ctx.finish().hex_encode().left(16), "depth": depth}
	return _sculpt_info


func _sculpt_for_bake() -> Image:
	return get_sculpt_image().duplicate() if sculpt_map != null else null


## Writes the bake (every cluster of it; while the game runs, the runtime mesh if one shows) to
## [param path] for other tools: glTF binary (.glb), glTF (.gltf) or OBJ (.obj with a .mtl), with
## the materials this node draws with as plain PBR materials (see [GADSMeshExporter]).
## ERR_UNCONFIGURED when there is nothing baked.
func export_baked(path: String) -> Error:
	if not baked and _view_mesh == null:
		return ERR_UNCONFIGURED
	var shown := get_baked_mesh() if _view_mesh == null else mesh
	if shown == null:
		return ERR_FILE_NOT_FOUND
	var meshes: Array = [shown]
	meshes.append_array(cluster_meshes_of(shown))
	var names := PackedStringArray()
	for i in meshes.size():
		names.append(String(name) if meshes.size() == 1 else "%s_cluster_%d" % [name, i])
	return GADSMeshExporter.export_meshes(meshes, path, _materials(), names)


# --- Streaming -----------------------------------------------------------------------------------

## Whether the bake streams now (see [member stream_bake]): while the game runs, for a saved bake
## with a geometry range and no runtime tessellation.
func is_streaming() -> bool:
	return stream_bake and baked and geometry_range > 0.0 and not view_dependent and not Engine.is_editor_hint() \
		and is_inside_tree() and source_mesh != null and not str(bake_stats.get("path", "")).is_empty()


## Whether the bake is in memory and shows near the camera (false while a streamed bake is out).
func is_bake_loaded() -> bool:
	return baked and mesh != null


## The distance (m, from the camera to the centre of the mesh's bounds, as visibility ranges
## measure) within which a streamed bake loads.
func get_stream_distance() -> float:
	return geometry_range + geometry_range_margin + stream_margin


## The bake: the mesh that shows, or for a streamed bake that is out, loaded from its file
## (without showing it). Null when not baked.
func get_baked_mesh() -> Mesh:
	if not baked:
		return null
	var shown := _static_mesh if _view_mesh != null else mesh
	if shown != null:
		return shown
	var path: String = bake_stats.get("path", "")
	return ResourceLoader.load(path) as Mesh if not path.is_empty() and ResourceLoader.exists(path) else null


## Checks the camera's distance now and loads or lets go of a streamed bake (see [member
## stream_bake]); runs by itself every [constant STREAM_INTERVAL] s. With [param wait], a load
## in progress or started here finishes before it returns (e.g. right after a teleport).
func update_stream(wait := false) -> void:
	if is_streaming():
		var distance := _stream_camera_distance()
		if is_inf(distance):
			pass # no camera: nothing changes
		elif mesh == null and distance <= get_stream_distance():
			_request_stream()
		elif mesh != null and distance > get_stream_distance() + stream_margin:
			_show_stream(null)
	if not _stream_request.is_empty():
		_poll_stream(wait)


## Starts loading the bake in the background (another node may hold it already: then it shows now).
func _request_stream() -> void:
	var path: String = bake_stats.get("path", "")
	if not _stream_request.is_empty() or path == _stream_failed:
		return
	if ResourceLoader.has_cached(path):
		_show_stream(ResourceLoader.load(path) as ArrayMesh)
		return
	if ResourceLoader.load_threaded_request(path, "ArrayMesh") != OK:
		_stream_failed = path
		push_warning("GADS: %s: cannot load its streamed bake %s; the source mesh draws with parallax." % [name, path])
		return
	_stream_request = path


func _poll_stream(wait: bool) -> void:
	var path := _stream_request
	var status := ResourceLoader.load_threaded_get_status(path)
	if status == ResourceLoader.THREAD_LOAD_IN_PROGRESS and not wait:
		return
	_stream_request = ""
	var loaded: ArrayMesh = null
	if status != ResourceLoader.THREAD_LOAD_INVALID_RESOURCE:
		loaded = ResourceLoader.load_threaded_get(path) as ArrayMesh
	if loaded == null:
		_stream_failed = path
		push_warning("GADS: %s: cannot load its streamed bake %s; the source mesh draws with parallax." % [name, path])
		return
	# Shown only while it is still wanted: the same bake, not shown meanwhile, the camera near.
	var distance := _stream_camera_distance()
	if is_streaming() and mesh == null and path == bake_stats.get("path", "") 			and (is_inf(distance) or distance <= get_stream_distance() + stream_margin):
		_show_stream(loaded)


## The nearest camera's distance to the centre of the mesh's bounds (INF without a camera): this
## node's camera and the manager's extra cameras (see [method GADSManager.get_stream_cameras]).
func _stream_camera_distance() -> float:
	var cam := _view_camera_node()
	if source_mesh == null:
		return INF
	var centre := (global_transform * source_mesh.get_aabb()).get_center()
	var distance := cam.global_position.distance_to(centre) if cam != null else INF
	for extra in GADSManager.get_stream_cameras():
		if is_instance_valid(extra):
			distance = minf(distance, (extra as Camera3D).global_position.distance_to(centre))
	return distance


## Shows [param m] (the loaded bake) or, with null, lets the bake go.
func _show_stream(m: ArrayMesh) -> void:
	mesh = m
	_sync_clusters()
	_update_fallback()
	bake_streamed.emit(m != null)


## Starts or stops the distance checks; a bake that stops streaming while it is out loads now.
func _update_stream() -> void:
	if not is_inside_tree():
		return
	if is_streaming():
		set_process(true)
		update_stream()
	elif baked and mesh == null and _view_mesh == null:
		if not _stream_request.is_empty():
			_poll_stream(true)
		var loaded := get_baked_mesh()
		if loaded != null:
			_show_stream(loaded as ArrayMesh)


## Whether the scene keeps the bake's path instead of the mesh (stream_bake on a saved bake).
func _stores_bake_path() -> bool:
	return stream_bake and baked and _view_mesh == null and not str(bake_stats.get("path", "")).is_empty()


# --- Clusters ------------------------------------------------------------------------------------

## Draw settings the cluster instances copy from the node (checked each frame while there are
## clusters; the visibility settings follow in _update_cluster_visibility()).
const CLUSTER_SYNCED: Array[StringName] = [&"material_override", &"material_overlay", &"cast_shadow", &"layers", &"gi_mode",
	&"lod_bias", &"transparency", &"extra_cull_margin", &"visibility_range_begin", &"visibility_range_end",
	&"visibility_range_begin_margin", &"visibility_range_end_margin", &"visibility_range_fade_mode", &"visibility_parent"]


## The other clusters of a clustered bake (the first is [param m] itself), from its metadata.
static func cluster_meshes_of(m: Mesh) -> Array:
	# A copy: callers may change it without touching the mesh's metadata (a mesh put into its own
	# list would keep itself alive).
	return (m.get_meta(&"gads_clusters", []) as Array).duplicate() if m != null else []


## How many instances draw the mesh: 1, or the clusters of a clustered bake (see
## [member cluster_triangles]).
func get_cluster_count() -> int:
	return 1 + _cluster_nodes.size()


## The internal children that draw a clustered bake's other clusters.
func get_cluster_nodes() -> Array[MeshInstance3D]:
	return _cluster_nodes


## Whether a property the clusters copy differs from [member _cluster_snapshot] (per frame: compared
## in place, no new array).
func _draw_changed() -> bool:
	var n := CLUSTER_SYNCED.size()
	var count := get_surface_override_material_count()
	if _cluster_snapshot.size() != n + count:
		return true
	for i in n:
		if get(CLUSTER_SYNCED[i]) != _cluster_snapshot[i]:
			return true
	for s in count:
		if get_surface_override_material(s) != _cluster_snapshot[n + s]:
			return true
	return false


func _draw_snapshot() -> Array:
	var out := []
	for p in CLUSTER_SYNCED:
		out.append(get(p))
	for s in get_surface_override_material_count():
		out.append(get_surface_override_material(s))
	return out


## One internal MeshInstance3D per cluster beyond the first, drawing like the node.
func _sync_clusters() -> void:
	var meshes: Array = cluster_meshes_of(mesh) if baked or _view_mesh != null else []
	while _cluster_nodes.size() > meshes.size():
		_cluster_nodes.pop_back().queue_free()
	while _cluster_nodes.size() < meshes.size():
		var mi := MeshInstance3D.new()
		mi.name = "GADSCluster%d" % (_cluster_nodes.size() + 2)
		add_child(mi, false, Node.INTERNAL_MODE_BACK)
		_cluster_nodes.append(mi)
	for i in meshes.size():
		var mi := _cluster_nodes[i]
		mi.mesh = meshes[i]
		for p in CLUSTER_SYNCED:
			if not String(p).begins_with("visibility"):
				mi.set(p, get(p))
		for s in mini(get_surface_override_material_count(), mi.get_surface_override_material_count()):
			mi.set_surface_override_material(s, get_surface_override_material(s))
		mi.set_instance_shader_parameter(BAKED_PARAMETER, 1.0)
		mi.set_instance_shader_parameter(CLUSTER_PARAMETER, float(i + 2))
		GADSMaterials.copy_variation(self, mi)
		_share_skin(mi)
	# The node itself draws the first cluster.
	if not meshes.is_empty() or float(get_instance_shader_parameter(CLUSTER_PARAMETER) if get_instance_shader_parameter(CLUSTER_PARAMETER) != null else 0.0) > 0.0:
		set_instance_shader_parameter(CLUSTER_PARAMETER, 1.0 if not meshes.is_empty() else 0.0)
	_update_cluster_visibility()
	if not _cluster_nodes.is_empty() and is_inside_tree():
		set_process(true)


## Clusters show and hide with the node: by its own visibility range, or (with a geometry range)
## all together by the fallback's. The fallback link is set on the rendering instances directly:
## a node's visibility_parent would also apply to its children, the fallback among them.
func _update_cluster_visibility() -> void:
	var parent := get_node_or_null(visibility_parent) if not visibility_parent.is_empty() else null
	for mi in _cluster_nodes:
		mi.visibility_range_begin = visibility_range_begin
		mi.visibility_range_end = visibility_range_end
		mi.visibility_range_begin_margin = visibility_range_begin_margin
		mi.visibility_range_end_margin = visibility_range_end_margin
		mi.visibility_range_fade_mode = visibility_range_fade_mode
		mi.visibility_parent = mi.get_path_to(parent) if parent != null else NodePath()
	var hlod := _owns_visibility_range and _fallback != null and not _cluster_nodes.is_empty()
	if hlod or _hlod:
		var target := _fallback.get_instance() if hlod else RID()
		RenderingServer.instance_set_visibility_parent(get_instance(), target)
		for mi in _cluster_nodes:
			RenderingServer.instance_set_visibility_parent(mi.get_instance(), target)
		_hlod = hlod
	_cluster_snapshot = _draw_snapshot()


## The rendering instances that show while the fallback is hidden (see _update_cluster_visibility()).
func get_fallback_dependents() -> Array[RID]:
	var out: Array[RID] = []
	if _hlod:
		out.append(get_instance())
		for mi in _cluster_nodes:
			out.append(mi.get_instance())
	return out


# --- Runtime (view-dependent) tessellation ------------------------------------------------------

## Tessellates for the current camera again on the next frame (with view_dependent, while the
## game runs), e.g. after a teleport or a change of the materials.
func refresh_view() -> void:
	_view_eye = Vector3.INF
	_update_view_processing()


## Whether a runtime tessellation runs in the background.
func is_view_tessellating() -> bool:
	return _view_baker != null


func _view_running() -> bool:
	return view_dependent and not Engine.is_editor_hint() and is_inside_tree() and source_mesh != null


## Called by GADSManager: the most triangles its shared budget leaves this mesh (-1: no shared
## budget) and how much coarser than [member pixel_error] to tessellate (its adaptive quality).
## A change of a quarter or more in the effective budget, or any change of the scale,
## re-tessellates.
func set_runtime_limits(max_triangles: int, pixel_scale: float) -> void:
	var before := get_runtime_max_triangles()
	var scale_before := _limit_scale
	_limit_triangles = max_triangles
	_limit_scale = maxf(pixel_scale, 1.0)
	var after := get_runtime_max_triangles()
	if absi(after - before) > before / 4 or not is_equal_approx(scale_before, _limit_scale):
		_view_eye = Vector3.INF


## The triangle budget the runtime tessellation uses: [member view_max_triangles], or less when a
## GADSManager shares a runtime_triangle_budget.
func get_runtime_max_triangles() -> int:
	return mini(view_max_triangles, _limit_triangles) if _limit_triangles >= 0 else view_max_triangles


## The pixel error the runtime tessellation keeps: [member pixel_error] times the adaptive
## quality's scale.
func get_runtime_pixel_error() -> float:
	return pixel_error * _limit_scale


func _update_view_processing() -> void:
	# The group GADSManager shares its runtime budget in (kept while out of the tree).
	if view_dependent and not Engine.is_editor_hint():
		add_to_group(&"gads_view_dependent")
	elif is_in_group(&"gads_view_dependent"):
		remove_from_group(&"gads_view_dependent")
	if _view_running():
		set_process(true)
	elif _view_baker != null or _view_mesh != null:
		_cancel_view_baker()
		_drop_view_mesh()
		_apply_parameter()
		_update_fallback()


func _cancel_view_baker() -> void:
	if _view_baker != null:
		_view_baker.cancel()
		_view_baker.finish()
		_view_baker = null


## Shows the mesh from before the runtime tessellation again.
func _drop_view_mesh() -> void:
	if _view_mesh != null:
		_view_mesh = null
		mesh = _static_mesh
		_static_mesh = null
		_sync_clusters()
	_view_eye = Vector3.INF


func _view_camera_node() -> Camera3D:
	if not view_camera.is_empty():
		return get_node_or_null(view_camera) as Camera3D
	return get_viewport().get_camera_3d() if get_viewport() != null else null


## Pixels per radian at the centre of the camera's view.
static func _focal_px(cam: Camera3D) -> float:
	var size := cam.get_viewport().get_visible_rect().size
	var extent := size.x if cam.keep_aspect == Camera3D.KEEP_WIDTH else size.y
	if cam.projection == Camera3D.PROJECTION_ORTHOGONAL:
		return extent / maxf(cam.size, 1e-6) # pixels per metre
	return extent / (2.0 * tan(deg_to_rad(cam.fov) * 0.5))


func _update_view() -> void:
	if _view_baker != null:
		if _view_baker.is_done():
			_finish_view()
		return
	var cam := _view_camera_node()
	if cam == null or not GADSMeshBaker.is_available():
		return
	var eye := cam.global_position
	var focal := _focal_px(cam)
	if _view_eye != Vector3.INF:
		var aabb := global_transform * source_mesh.get_aabb()
		var dist := maxf(_aabb_distance(aabb, _view_eye), maxf(aabb.get_longest_axis_size() * 0.02, 0.05))
		var moved := eye.distance_to(_view_eye) > view_refresh * dist
		var zoomed := absf(focal - _view_focal) > 0.25 * _view_focal
		if not moved and not zoomed and global_transform.is_equal_approx(_view_xform):
			return
	_start_view(cam, eye, focal)


static func _aabb_distance(aabb: AABB, p: Vector3) -> float:
	var q := p.clamp(aabb.position, aabb.end)
	return p.distance_to(q)


func _start_view(cam: Camera3D, eye: Vector3, focal: float) -> void:
	_view_eye = eye
	_view_focal = focal
	_view_xform = global_transform
	if _max_depth() <= 0.0:
		return
	var settings := get_bake_settings()
	settings.erase("collision")
	settings["lods"] = false
	settings["max_triangles"] = get_runtime_max_triangles()
	if cam.projection == Camera3D.PROJECTION_ORTHOGONAL:
		settings["max_error"] = maxf(settings["max_error"], get_runtime_pixel_error() / focal)
	else:
		settings["view_dependent"] = true
		settings["view_position"] = eye
		settings["pixel_error"] = get_runtime_pixel_error()
		settings["focal_px"] = focal
	_view_baker = GADSMeshBaker.new()
	_view_baker.sculpt_image = _sculpt_for_bake()
	_view_baker.image_cache = _view_images
	_view_baker.setup(source_mesh, _materials(), _bake_transform(), settings)
	if not _view_baker.start():
		push_warning("GADS: %s: runtime tessellation failed: %s" % [name, _view_baker.error])
		_view_baker = null


func _finish_view() -> void:
	var baker := _view_baker
	_view_baker = null
	if not baker.finish():
		if baker.error != "cancelled":
			push_warning("GADS: %s: runtime tessellation failed: %s" % [name, baker.error])
		return
	if _view_mesh == null:
		_static_mesh = mesh
	_view_mesh = baker.mesh
	view_stats = baker.stats.duplicate()
	view_stats["view_position"] = _view_eye
	mesh = _view_mesh
	_apply_parameter()
	_sync_clusters()
	_update_fallback()
	view_tessellated.emit(view_stats)
