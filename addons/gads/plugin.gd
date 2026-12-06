@tool
extends EditorPlugin
## GADS editor integration: registers the shader globals the materials read and
## adds Project > Tools entries: add the GADSManager node, add a GADSDisplacementField3D for
## the selected ground, convert materials (undoable), turn selected meshes into
## GADSMeshInstance3D and bake them (undoable), bake the ground of the selected field, prepare
## height maps selected in the FileSystem dock, create materials from texture sets selected
## there, generate procedural materials, and validate the setup. GADSMeshInstance3D gets
## Bake / Rebuild / Clear buttons in the inspector; the GADS bottom panel profiles the scene; the
## scene import options get a GADS section (GADSImportTools).

const MENU_ADD_NODE := "GADS: Add GADSManager Node"
const MENU_ADD_FIELD := "GADS: Add GADSDisplacementField3D for Selected Ground"
const MENU_CONVERT := "GADS: Convert Materials (Selected)"
const MENU_BAKE := "GADS: Bake Ground of Selected Field"
const MENU_MESH_CONVERT := "GADS: Make Selected Meshes GADSMeshInstance3D"
const MENU_MESH_BAKE := "GADS: Bake Selected GADSMeshInstance3D"
const MENU_HEIGHT := "GADS: Prepare Height Maps (FileSystem Selection)"
const MENU_VALIDATE := "GADS: Validate Setup"
const MENU_TEXTURE_SET := "GADS: Create Material from Selected Textures"
const MENU_PROCEDURAL := "GADS: Generate Procedural Material..."
const MENU_CLEAN_CACHE := "GADS: Clean Bake Cache..."
const MENU_VOXEL_GI := "GADS: Bake Selected VoxelGI (GADS Colours)"
const MENUS: Array[String] = [MENU_ADD_NODE, MENU_ADD_FIELD, MENU_CONVERT, MENU_MESH_CONVERT, MENU_MESH_BAKE, MENU_BAKE,
	MENU_HEIGHT, MENU_TEXTURE_SET, MENU_PROCEDURAL, MENU_CLEAN_CACHE, MENU_VOXEL_GI, MENU_VALIDATE]
const MeshInspector := preload("res://addons/gads/editor/gads_mesh_inspector.gd")
const TerrainInspector := preload("res://addons/gads/editor/gads_terrain_inspector.gd")
const PaintInspector := preload("res://addons/gads/editor/gads_paint_inspector.gd")
const MaterialInspector := preload("res://addons/gads/editor/gads_material_inspector.gd")
const ProfilerPanel := preload("res://addons/gads/editor/gads_profiler_panel.gd")
const ImportPlugin := preload("res://addons/gads/editor/gads_import_plugin.gd")
const HeightImporter := preload("res://addons/gads/editor/gads_height_importer.gd")
const ExportPlugin := preload("res://addons/gads/editor/gads_export_plugin.gd")
## Editor setting: offer to create GADS materials when a texture set is imported.
const OFFER_SETTING := "gads/texture_sets/offer_materials_on_import"
## Editor setting: bake a selected GADSMeshInstance3D again by itself once its bake is stale (a
## material's depth, a setting or, for world-mapped materials, its place changed) and the change
## has settled, so the viewport shows the edit.
const LIVE_SETTING := "gads/bake/live_rebake"
## Seconds between looks at the selection for live rebakes.
const LIVE_INTERVAL := 0.5

var _mesh_inspector: EditorInspectorPlugin
var _terrain_inspector: EditorInspectorPlugin
var _eroding: GADSTerrain3D # a GDScript erosion runs for it on a worker thread (see erode_terrain)
var _erode_task := -1
var _paint_inspector: EditorInspectorPlugin
var _material_inspector: EditorInspectorPlugin
var _stroke_node: Node3D # the node of the stroke in progress (null: none)
var _stroke_before: Image # its sculpt map (a terrain: its edited map) before the stroke (null: it had none)
var _stroke_kind := "" # a terrain stroke: "height", "splat" or "holes"
var _stroke_original: Texture2D # a terrain's map before the stroke made it editable
var _stroke_was_editable := true
var _stroke_rect := Rect2i() # a terrain stroke's grid vertices
var _stroke_flatten := NAN # the height Flatten levels to during the stroke
var _pick_cache := {}
var _painter: GADSVertexPaint # a Paint stroke's painter (null: none)
var _paint_before: Array # its colours before the stroke
var _paint_before_mesh: Mesh # the node's mesh before the stroke (the original when it made the copy)
var _brush := {} # the Sculpt tool's cursor: "camera", "position", "normal", "radius" (world), or empty
var _profiler_panel: Control
var _import_plugin: EditorScenePostImportPlugin
var _export_plugin: EditorExportPlugin
var _height_importer: EditorImportPlugin
var _creating := 0 # create_materials() calls in progress: their imports are no downloads
var _offer_armed := false # after the editor's first scan (a fresh project's textures are no downloads)
var _offered := {} # "dir/name" of the texture sets offered this session
var _offer_pending := {} # "dir/name" -> texture set, offered together once the imports settle
var _offer_dialog: ConfirmationDialog
var _live_timer := 0.0
## Instance id -> the stale key seen at the last look (a key must hold for two looks).
var _live_keys := {}
## Instance id -> when (msec) to look at it next: a mesh whose key is slow to compute (a large
## mesh embedded in the scene is hashed) is looked at less often, at most 5 % of the time.
var _live_next := {}


func _enable_plugin() -> void:
	GADSGlobals.ensure_registered(true)


func _enter_tree() -> void:
	GADSGlobals.ensure_registered(true)
	add_tool_menu_item(MENU_ADD_NODE, add_manager_node)
	add_tool_menu_item(MENU_ADD_FIELD, add_field_for_selection)
	add_tool_menu_item(MENU_CONVERT, convert_selection)
	add_tool_menu_item(MENU_MESH_CONVERT, convert_selected_meshes)
	add_tool_menu_item(MENU_MESH_BAKE, bake_selected_meshes)
	add_tool_menu_item(MENU_BAKE, bake_selected_field)
	add_tool_menu_item(MENU_HEIGHT, prepare_selected_height_maps)
	add_tool_menu_item(MENU_TEXTURE_SET, create_materials_from_selection)
	add_tool_menu_item(MENU_PROCEDURAL, generate_procedural_dialog)
	add_tool_menu_item(MENU_CLEAN_CACHE, clean_bake_cache_dialog)
	add_tool_menu_item(MENU_VOXEL_GI, bake_selected_voxel_gi)
	add_tool_menu_item(MENU_VALIDATE, validate)
	_mesh_inspector = MeshInspector.new()
	_mesh_inspector.undo_redo = get_undo_redo()
	_mesh_inspector.fill = fill_paint
	add_inspector_plugin(_mesh_inspector)
	_paint_inspector = PaintInspector.new()
	_paint_inspector.fill = fill_paint
	add_inspector_plugin(_paint_inspector)
	_material_inspector = MaterialInspector.new()
	_material_inspector.undo_redo = get_undo_redo()
	add_inspector_plugin(_material_inspector)
	_terrain_inspector = TerrainInspector.new()
	_terrain_inspector.edit_heights = edit_terrain_heights
	_terrain_inspector.erode = erode_terrain
	_terrain_inspector.is_eroding = is_eroding
	add_inspector_plugin(_terrain_inspector)
	_profiler_panel = ProfilerPanel.new()
	_profiler_panel.undo_redo = get_undo_redo()
	add_control_to_bottom_panel(_profiler_panel, "GADS")
	_import_plugin = ImportPlugin.new()
	add_scene_post_import_plugin(_import_plugin)
	_export_plugin = ExportPlugin.new()
	add_export_plugin(_export_plugin)
	_height_importer = HeightImporter.new()
	add_import_plugin(_height_importer)
	var es := EditorInterface.get_editor_settings()
	if not es.has_setting(OFFER_SETTING):
		es.set_setting(OFFER_SETTING, true)
	es.set_initial_value(OFFER_SETTING, true, false)
	es.add_property_info({"name": OFFER_SETTING, "type": TYPE_BOOL})
	if not es.has_setting(LIVE_SETTING):
		es.set_setting(LIVE_SETTING, true)
	es.set_initial_value(LIVE_SETTING, true, false)
	es.add_property_info({"name": LIVE_SETTING, "type": TYPE_BOOL})
	var fs := EditorInterface.get_resource_filesystem()
	fs.resources_reimported.connect(_on_resources_reimported)
	fs.filesystem_changed.connect(_arm_offers)


func _exit_tree() -> void:
	if _erode_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_erode_task) # its result is dropped
		_erode_task = -1
	GADSTerrainEdit.set_locked(_eroding, false)
	_eroding = null
	for item in MENUS:
		remove_tool_menu_item(item)
	var fs := EditorInterface.get_resource_filesystem()
	if fs.resources_reimported.is_connected(_on_resources_reimported):
		fs.resources_reimported.disconnect(_on_resources_reimported)
	if fs.filesystem_changed.is_connected(_arm_offers):
		fs.filesystem_changed.disconnect(_arm_offers)
	if get_offer_dialog() != null:
		_offer_dialog.queue_free()
	remove_inspector_plugin(_mesh_inspector)
	_mesh_inspector = null
	remove_inspector_plugin(_terrain_inspector)
	_terrain_inspector = null
	remove_inspector_plugin(_paint_inspector)
	_paint_inspector = null
	remove_inspector_plugin(_material_inspector)
	_material_inspector = null
	remove_control_from_bottom_panel(_profiler_panel)
	_profiler_panel.queue_free()
	_profiler_panel = null
	remove_scene_post_import_plugin(_import_plugin)
	_import_plugin = null
	remove_export_plugin(_export_plugin)
	_export_plugin = null
	remove_import_plugin(_height_importer)
	_height_importer = null


## The GADS bottom panel (profiler, recommendations, Optimize for Target).
func get_profiler_panel() -> Control:
	return _profiler_panel


func _add_node_undoable(parent: Node, node: Node, action: String) -> void:
	var root := EditorInterface.get_edited_scene_root()
	var ur := get_undo_redo()
	ur.create_action(action)
	ur.add_do_method(parent, "add_child", node, true)
	ur.add_do_method(self, "_set_owner_recursive", node, root)
	ur.add_do_reference(node)
	ur.add_undo_method(parent, "remove_child", node)
	ur.commit_action()
	EditorInterface.get_selection().clear()
	EditorInterface.get_selection().add_node(node)


func _set_owner_recursive(node: Node, owner_node: Node) -> void:
	node.owner = owner_node
	for child in node.get_children():
		_set_owner_recursive(child, owner_node)


func add_manager_node() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		push_warning("GADS: open a 3D scene first.")
		return
	if not root.find_children("*", "GADSManager", true, false).is_empty():
		push_warning("GADS: this scene already has a GADSManager node.")
		return
	var node := GADSManager.new()
	node.name = "GADSManager"
	_add_node_undoable(root, node, "Add GADSManager node")


## A GADSDisplacementField3D whose layers are the world-planar GADS materials of the selected meshes;
## the meshes join the ground group (undoable as one action).
func add_field_for_selection() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		return
	var layers: Array[ShaderMaterial] = []
	var meshes: Array[MeshInstance3D] = []
	for node in EditorInterface.get_selection().get_selected_nodes():
		var candidates: Array = [node] + node.find_children("*", "MeshInstance3D", true, false)
		for c in candidates:
			var mi := c as MeshInstance3D
			if mi == null or mi.mesh == null:
				continue
			meshes.append(mi)
			for s in mi.mesh.get_surface_count():
				var m := GADSGroundBake.surface_material(mi, s) as ShaderMaterial
				var info := GADSMaterials.parse(m.shader) if m != null else {}
				if not info.is_empty() and info["mapping"] == GADSMaterials.Mapping.WORLD and not layers.has(m) and layers.size() < GADSDisplacementField3D.MAX_LAYERS:
					layers.append(m)
	if layers.is_empty():
		push_warning("GADS: select ground meshes that use world-planar GADS materials.")
		return
	var field := GADSDisplacementField3D.new()
	field.name = "GADSDisplacementField3D"
	field.layers = layers
	var ur := get_undo_redo()
	ur.create_action("Add GADSDisplacementField3D")
	ur.add_do_method(root, "add_child", field, true)
	ur.add_do_property(field, "owner", root)
	ur.add_do_reference(field)
	ur.add_undo_method(root, "remove_child", field)
	for mi in meshes:
		if not mi.is_in_group(field.ground_group):
			ur.add_do_method(mi, "add_to_group", field.ground_group, true)
			ur.add_undo_method(mi, "remove_from_group", field.ground_group)
	ur.commit_action()


## Converts the BaseMaterial3D height-map materials under the selection (or the whole scene when
## nothing is selected) into GADS materials, as one undoable action.
func convert_selection() -> void:
	var roots: Array[Node] = []
	roots.append_array(EditorInterface.get_selection().get_selected_nodes())
	if roots.is_empty() and EditorInterface.get_edited_scene_root() != null:
		roots.append(EditorInterface.get_edited_scene_root())
	var planned := GADSMaterialConverter.plan(roots)
	var assignments: Array = planned["assignments"]
	for s: Dictionary in planned["skipped"]:
		print("GADS: not converted %s on %s: %s" % [s["material"].resource_name, s["node"].name, s["reason"]])
	if assignments.is_empty():
		print("GADS: no convertible materials.")
		return
	var ur := get_undo_redo()
	ur.create_action("Convert materials to GADS")
	for a: Dictionary in assignments:
		if a["surface"] < 0:
			var property := GADSMaterialConverter.slot_property(a["surface"])
			ur.add_do_property(a["node"], property, a["to"])
			ur.add_undo_property(a["node"], property, a["previous"])
		else:
			ur.add_do_method(a["node"], "set_surface_override_material", a["surface"], a["to"])
			ur.add_undo_method(a["node"], "set_surface_override_material", a["surface"], a["previous"])
		ur.add_do_reference(a["to"])
	ur.commit_action()
	print("GADS: converted %d material(s) on %d surface(s); check height_m of each." % [planned["converted"], assignments.size()])


## The selected MeshInstance3D nodes (and those under them) that are not GADSMeshInstance3D yet,
## or that are when [param baked_type] is true.
func _selected_meshes(baked_type: bool) -> Array[MeshInstance3D]:
	var out: Array[MeshInstance3D] = []
	for node in EditorInterface.get_selection().get_selected_nodes():
		var candidates: Array = [node] + node.find_children("*", "MeshInstance3D", true, false)
		for c in candidates:
			if c is MeshInstance3D and (c is GADSMeshInstance3D) == baked_type and not out.has(c):
				out.append(c)
	return out


## Gives the selected MeshInstance3D nodes the GADSMeshInstance3D script (their mesh becomes the
## source mesh), as one undoable action. Nodes with a script of their own are left alone.
func convert_selected_meshes() -> void:
	var meshes := _selected_meshes(false).filter(func(mi: MeshInstance3D) -> bool: return mi.get_script() == null and mi.mesh != null)
	if meshes.is_empty():
		push_warning("GADS: select MeshInstance3D nodes that have a mesh and no script.")
		return
	var script: Script = load("res://addons/gads/geometry/gads_mesh_instance_3d.gd")
	var ur := get_undo_redo()
	ur.create_action("Make meshes GADSMeshInstance3D")
	for mi: MeshInstance3D in meshes:
		ur.add_do_method(mi, "set_script", script)
		ur.add_do_property(mi, "source_mesh", mi.mesh)
		ur.add_undo_method(mi, "set_script", null)
		ur.add_undo_property(mi, "mesh", mi.mesh)
	ur.commit_action()
	print("GADS: %d mesh(es) are GADSMeshInstance3D now; bake them from the inspector or Project > Tools." % meshes.size())


## Bakes the selected GADSMeshInstance3D nodes one after the other (blocking), as one undoable
## action.
func bake_selected_meshes() -> void:
	var meshes := _selected_meshes(true)
	if meshes.is_empty():
		push_warning("GADS: select GADSMeshInstance3D nodes.")
		return
	var before := {}
	var after := {}
	for mi: GADSMeshInstance3D in meshes:
		var state := mi.get_bake_state()
		if mi.bake() == OK:
			before[mi] = state
			after[mi] = mi.get_bake_state()
			print("GADS: baked %s: %s" % [mi.name, mi.get_bake_summary().replace("\n", " ")])
	if after.is_empty():
		return
	var ur := get_undo_redo()
	ur.create_action("Bake GADS meshes")
	for mi: GADSMeshInstance3D in after:
		ur.add_do_method(mi, "set_bake_state", after[mi])
		ur.add_undo_method(mi, "set_bake_state", before[mi])
	ur.commit_action(false)


## Bakes the selected VoxelGI nodes with GADSGI (GADS surfaces bounce their colours, where the
## engine's own Bake makes them white), saves each one's data next to the scene
## (<scene>_<node>_voxelgi.res) and makes it one undoable action.
func bake_selected_voxel_gi() -> void:
	var gis: Array[VoxelGI] = []
	for node in EditorInterface.get_selection().get_selected_nodes():
		if node is VoxelGI:
			gis.append(node)
	if gis.is_empty():
		push_warning("GADS: select VoxelGI nodes.")
		return
	var scene_path := EditorInterface.get_edited_scene_root().scene_file_path if EditorInterface.get_edited_scene_root() != null else ""
	var ur := get_undo_redo()
	ur.create_action("Bake VoxelGI (GADS colours)")
	for gi in gis:
		var before: VoxelGIData = gi.data
		var swapped := GADSGI.bake_voxel_gi(gi)
		var data := gi.data
		if data != null and not scene_path.is_empty():
			var path := "%s_%s_voxelgi.res" % [scene_path.get_basename(), String(gi.name).to_snake_case()]
			if ResourceSaver.save(data, path) == OK:
				data.take_over_path(path)
				EditorInterface.get_resource_filesystem().update_file(path)
		print("GADS: baked %s (%d GADS surfaces in their colours)" % [gi.name, swapped])
		ur.add_do_property(gi, "data", data)
		ur.add_undo_property(gi, "data", before)
	ur.commit_action(false)


## Bakes the selected field's ground and saves it next to the scene as <scene>_ground.res.
func bake_selected_field() -> void:
	var field: GADSDisplacementField3D = null
	for node in EditorInterface.get_selection().get_selected_nodes():
		if node is GADSDisplacementField3D:
			field = node
	var root := EditorInterface.get_edited_scene_root()
	if field == null or root == null:
		push_warning("GADS: select a GADSDisplacementField3D.")
		return
	var meshes := GADSGroundBake.collect_ground(field.get_tree(), field.ground_group)
	var bake := await GADSGroundBake.bake(meshes, field.layers, field.bake_texel_size)
	if bake == null:
		return
	if not is_instance_valid(field) or not is_instance_valid(root) or EditorInterface.get_edited_scene_root() != root:
		push_warning("GADS: the scene changed during the bake; nothing was saved.")
		return
	var scene_path := root.scene_file_path
	var path := (scene_path.get_basename() if not scene_path.is_empty() else "res://" + root.name.to_snake_case()) + "_ground.res"
	var err := ResourceSaver.save(bake, path)
	if err != OK:
		push_error("GADS: cannot save %s (%s)" % [path, error_string(err)])
		return
	# Load it back through the cache so the scene refers to the file. A re-bake overwrites the file,
	# and a plain load() would return the previous bake from the cache while it is in use:
	# CACHE_MODE_REPLACE refreshes that instance with the new data instead (undo cannot bring the
	# old bake back; its file is overwritten).
	bake = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)
	var ur := get_undo_redo()
	ur.create_action("Bake GADSDisplacementField3D ground")
	ur.add_do_property(field, "ground_bake", bake)
	ur.add_undo_property(field, "ground_bake", field.ground_bake)
	ur.commit_action()
	print("GADS: baked %s (%d x %d texels of %.2f m)." % [path, bake.get_size().x, bake.get_size().y, bake.texel_size])


## For each image selected in the FileSystem dock writes <name>_gads_height.exr next to it.
func prepare_selected_height_maps() -> void:
	var done := 0
	for path in EditorInterface.get_selected_paths():
		if not path.get_extension().to_lower() in ["png", "jpg", "jpeg", "exr", "webp", "tga", "bmp", "hdr"] + GADSHeightImport.RAW_EXTENSIONS:
			continue
		var dst := path.get_basename() + "_gads_height.exr"
		var stats := GADSHeightTools.convert_to_half_exr(path, dst)
		if not stats.is_empty():
			done += 1
			print("GADS: %s -> %s (source 1st / 99th percentile %.3f / %.3f, %d distinct levels)" % [path, dst, stats["p1"], stats["p99"], stats["levels"]])
	if done == 0:
		push_warning("GADS: select height map images in the FileSystem dock.")
	else:
		EditorInterface.get_resource_filesystem().scan()


## Creates a GADS material for every texture set among the files selected in the FileSystem dock
## (see GADSTextureSet): a dialog shows each set's files and the proposed size, depth and mapping.
func create_materials_from_selection() -> void:
	var sets := GADSTextureSet.detect(EditorInterface.get_selected_paths())
	if sets.is_empty():
		push_warning("GADS: select the images of a texture set (BaseColor, Normal, Roughness, Height, ...) in the FileSystem dock.")
		return
	materials_dialog(sets, "Create GADS Materials")


# --- Offer on import ------------------------------------------------------------------------------

func _arm_offers() -> void:
	# The first scan after the editor starts imports what is already there; its imports are
	# reported right after this signal, so the offers start a frame later.
	if not EditorInterface.get_resource_filesystem().is_scanning():
		EditorInterface.get_resource_filesystem().filesystem_changed.disconnect(_arm_offers)
		set.call_deferred(&"_offer_armed", true)


## The texture sets among [param paths] worth a material: outside res://addons, with a colour map
## and a height or normal map, and no "<name>_gads.tres" next to them yet. Each set is completed
## with the other images of its folder.
static func offerable_sets(paths: PackedStringArray) -> Array:
	var dirs := {}
	for path in paths:
		if path.begins_with("res://addons/") or path.get_file().contains("_gads_"):
			continue
		if path.get_extension().to_lower() in GADSTextureSet.IMAGE_EXTENSIONS:
			dirs[path.get_base_dir()] = true
	var out := []
	for dir: String in dirs:
		var files := PackedStringArray()
		for f in DirAccess.get_files_at(dir):
			if not f.contains("_gads_"):
				files.append(dir.path_join(f))
		for s: Dictionary in GADSTextureSet.detect(files):
			var roles: Dictionary = s["files"]
			var touched := false
			for p: String in roles.values():
				touched = touched or paths.has(p)
			if touched and roles.has("albedo") and (roles.has("height") or roles.has("normal")) \
					and not FileAccess.file_exists(String(s["dir"]).path_join("%s_gads.tres" % s["name"])):
				out.append(s)
	return out


func _on_resources_reimported(paths: PackedStringArray) -> void:
	if not _offer_armed or _creating > 0 or DisplayServer.get_name() == "headless" or not EditorInterface.get_editor_settings().get_setting(OFFER_SETTING):
		return
	for s: Dictionary in offerable_sets(paths):
		var key := "%s/%s" % [s["dir"], s["name"]]
		if not _offered.has(key):
			_offered[key] = true
			_offer_pending[key] = s
	if not _offer_pending.is_empty():
		_offer.call_deferred()


## The dialog offering materials for the texture sets just imported (null when none is open).
func _process(delta: float) -> void:
	_live_timer += delta
	if _live_timer >= LIVE_INTERVAL:
		_live_timer = 0.0
		live_rebake_step()


## One look at the selection for live rebakes ([constant LIVE_SETTING]): a selected, baked
## GADSMeshInstance3D whose bake is stale with the same inputs as at the last look (the change has
## settled: a slider is no longer moving) bakes again in the background, from the cache when it
## can. No undo entry: undoing the edit makes the bake stale again and it follows. Returns how
## many bakes it started.
func live_rebake_step() -> int:
	if not bool(EditorInterface.get_editor_settings().get_setting(LIVE_SETTING)):
		_live_keys.clear()
		return 0
	var started := 0
	var seen := {}
	for n in EditorInterface.get_selection().get_selected_nodes():
		var mi := n as GADSMeshInstance3D
		if mi == null or not mi.baked or mi.is_baking() or not mi.is_inside_tree() or mi.get_relief_depth() <= 0.0:
			continue
		var id := mi.get_instance_id()
		seen[id] = true
		if Time.get_ticks_msec() < int(_live_next.get(id, 0)):
			continue
		var t0 := Time.get_ticks_usec()
		var key := mi.compute_bake_key()
		_live_next[id] = Time.get_ticks_msec() + int((Time.get_ticks_usec() - t0) * 20 / 1000)
		if key == mi.bake_key:
			_live_keys.erase(id)
		elif _live_keys.get(id, "") != key:
			_live_keys[id] = key
		else:
			_live_keys.erase(id)
			if mi.bake_async() == OK:
				started += 1
	for id: int in _live_keys.keys():
		if not seen.has(id):
			_live_keys.erase(id)
	for id: int in _live_next.keys():
		if not seen.has(id):
			_live_next.erase(id)
	return started


func get_offer_dialog() -> ConfirmationDialog:
	return _offer_dialog if is_instance_valid(_offer_dialog) else null


func _offer() -> void:
	# Files dropped together may arrive in more than one import: offer them together.
	await (Engine.get_main_loop() as SceneTree).create_timer(0.5).timeout
	if _offer_pending.is_empty() or get_offer_dialog() != null:
		return
	var sets := []
	for s: Dictionary in _offer_pending.values():
		if not FileAccess.file_exists(String(s["dir"]).path_join("%s_gads.tres" % s["name"])):
			sets.append(s)
	_offer_pending.clear()
	if not sets.is_empty():
		print("GADS: new texture set(s) imported: %s" % ", ".join(sets.map(func(t: Dictionary) -> String: return t["name"])))
		_offer_dialog = materials_dialog(sets, "New Texture Set: Create GADS Materials?",
			"Imported textures make up a texture set (turn this off in Editor Settings > %s)." % OFFER_SETTING)


## The dialog that proposes a size, depth and mapping for each of [param sets] and creates their
## materials on Create.
func materials_dialog(sets: Array, title: String, intro := "") -> ConfirmationDialog:
	var dialog := ConfirmationDialog.new()
	dialog.title = title
	dialog.ok_button_text = "Create"
	var box := VBoxContainer.new()
	dialog.add_child(box)
	if not intro.is_empty():
		var intro_label := Label.new()
		intro_label.text = intro
		box.add_child(intro_label)
	var rows := []
	for s: Dictionary in sets:
		var rec := GADSTextureSet.recommend(s)
		var label := Label.new()
		var roles: Array = (s["files"] as Dictionary).keys()
		label.text = "%s  (%s%s)" % [s["name"], ", ".join(roles), ", DirectX normal" if s["normal_dx"] else ""]
		box.add_child(label)
		for note: String in rec["notes"]:
			var n := Label.new()
			n.text = "    " + note
			n.modulate = Color(1, 1, 1, 0.7)
			box.add_child(n)
		var grid := GridContainer.new()
		grid.columns = 8
		box.add_child(grid)
		# The kind of surface its name suggests (Surface detected: Rock): how the relief is drawn.
		var surface_label := Label.new()
		surface_label.text = "Surface"
		grid.add_child(surface_label)
		var surface := OptionButton.new()
		surface.name = "Surface"
		surface.add_item("None")
		var ids := GADSSurfacePresets.ids()
		for id in ids:
			surface.add_item(GADSSurfacePresets.label(id))
		surface.select(ids.find(rec["surface"]) + 1)
		surface.tooltip_text = "The surface preset: depth per metre of texture, inward / outward relief, steps, self-shadow, cavity and edge shading (GADSSurfacePresets). Detected from the name."
		grid.add_child(surface)
		var size := _spin(grid, "Texture size (m)", 0.05, 100.0, 0.05, rec["texture_size_m"].x)
		var depth := _spin(grid, "Relief depth (cm)", 0.1, 100.0, 0.1, rec["height_m"] * 100.0)
		var mapping_label := Label.new()
		mapping_label.text = "Mapping"
		grid.add_child(mapping_label)
		var mapping := OptionButton.new()
		for m in ["UV", "World-planar (ground)", "Triplanar"]:
			mapping.add_item(m)
		mapping.select(rec["mapping"])
		grid.add_child(mapping)
		# The depth follows the texture size and the surface until it is edited.
		var follow := func(_v: Variant = null) -> void:
			var id: String = ids[surface.selected - 1] if surface.selected > 0 else ""
			var per_m := GADSSurfacePresets.depth_per_metre(id) if not id.is_empty() else GADSTextureSet.DEPTH_PER_METRE
			depth.value = snappedf(per_m * size.value * 100.0, 0.1)
		size.value_changed.connect(follow)
		surface.item_selected.connect(func(i: int) -> void:
			follow.call()
			if i > 0:
				mapping.select(GADSSurfacePresets.PRESETS[ids[i - 1]]["mapping"]))
		rows.append({"set": s, "size": size, "depth": depth, "mapping": mapping, "surface": surface})
	dialog.confirmed.connect(func() -> void:
		var options := []
		for r: Dictionary in rows:
			var surface_index := (r["surface"] as OptionButton).selected
			options.append({"texture_size_m": (r["size"] as SpinBox).value, "height_m": (r["depth"] as SpinBox).value / 100.0,
				"mapping": (r["mapping"] as OptionButton).selected,
				"surface": GADSSurfacePresets.ids()[surface_index - 1] if surface_index > 0 else ""})
		create_materials(sets, options)
		dialog.queue_free())
	dialog.canceled.connect(dialog.queue_free)
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered(Vector2i(640, 0))
	return dialog


static func _spin(parent: Control, text: String, lo: float, hi: float, step: float, value: float) -> SpinBox:
	var label := Label.new()
	label.text = text
	parent.add_child(label)
	var spin := SpinBox.new()
	spin.min_value = lo
	spin.max_value = hi
	spin.step = step
	spin.value = value
	parent.add_child(spin)
	return spin


## Creates the materials of [param sets] (GADSTextureSet.detect()) with [param options] (per set:
## {"texture_size_m", "height_m", "mapping", "surface" (a GADSSurfacePresets id, optional)}): writes the prepared textures, imports them and saves
## "<name>_gads.tres" next to each set. Returns the material paths.
func create_materials(sets: Array, options: Array) -> PackedStringArray:
	_creating += 1
	var created: PackedStringArray = await _create_materials(sets, options)
	_creating -= 1
	return created


func _create_materials(sets: Array, options: Array) -> PackedStringArray:
	var fs := EditorInterface.get_resource_filesystem()
	var created := PackedStringArray()
	var uses := []
	for s: Dictionary in sets:
		uses.append(GADSTextureSet.prepare(s))
	# Import every file the materials use: the written ones (*_gads_*, afresh even when an older
	# version was imported), and the set's own, whose import settings prepare() may have set for
	# 3D use (a few textures; unchanged ones import quickly).
	var pending := PackedStringArray()
	for use: Dictionary in uses:
		for path: String in use.values():
			if not pending.has(path):
				pending.append(path)
	await import_files(pending)
	for i in sets.size():
		var s: Dictionary = sets[i]
		var o: Dictionary = options[i] if i < options.size() else {}
		var use: Dictionary = uses[i]
		var size := float(o.get("texture_size_m", 2.0))
		var params := {"texture_size_m": Vector2(size, size), "height_m": float(o.get("height_m", GADSTextureSet.DEPTH_PER_METRE * size))}
		var path := String(s["dir"]).path_join("%s_gads.tres" % s["name"])
		var material := GADSTextureSet.create_material(use, params, int(o.get("mapping", GADSMaterials.Mapping.UV)), GADSMaterials.Quality.POM_SELF_SHADOW, path,
			String(o.get("surface", "")))
		if material != null and FileAccess.file_exists(path):
			fs.update_file(path)
			created.append(path)
			print("GADS: created %s (%s)" % [path, ", ".join(use.keys())])
	if not created.is_empty():
		EditorInterface.select_file(created[0])
	return created


## Asks for a procedural kind, its size, seed, scale, tile, depth, mapping, name and folder, then
## runs [method generate_procedural_material].
func generate_procedural_dialog() -> void:
	var dialog := ConfirmationDialog.new()
	dialog.title = "Generate Procedural GADS Material"
	dialog.ok_button_text = "Generate"
	var grid := GridContainer.new()
	grid.columns = 2
	dialog.add_child(grid)
	var add_row := func(text: String, control: Control) -> void:
		var label := Label.new()
		label.text = text
		grid.add_child(label)
		grid.add_child(control)
	var kinds := GADSProcedural.get_kinds()
	var kind := OptionButton.new()
	for k in kinds:
		kind.add_item(k.capitalize())
	add_row.call("Kind", kind)
	var size := OptionButton.new()
	for px in [256, 512, 1024, 2048]:
		size.add_item("%d px" % px)
	size.select(1)
	add_row.call("Size", size)
	var make_spin := func(lo: float, hi: float, step: float, value: float) -> SpinBox:
		var spin := SpinBox.new()
		spin.min_value = lo
		spin.max_value = hi
		spin.step = step
		spin.value = value
		return spin
	var seed_spin: SpinBox = make_spin.call(0, 99999, 1, 1)
	add_row.call("Seed", seed_spin)
	var scale: SpinBox = make_spin.call(1, 64, 1, 4)
	add_row.call("Features per tile", scale)
	var tile: SpinBox = make_spin.call(0.1, 50.0, 0.1, 1.0)
	add_row.call("Tile size (m)", tile)
	var depth: SpinBox = make_spin.call(0.1, 100.0, 0.1, 3.0)
	add_row.call("Relief depth (cm)", depth)
	var mapping := OptionButton.new()
	for m in ["UV", "World-planar (ground)", "Triplanar"]:
		mapping.add_item(m)
	add_row.call("Mapping", mapping)
	var name_edit := LineEdit.new()
	add_row.call("Name", name_edit)
	var dir_edit := LineEdit.new()
	var selected := EditorInterface.get_selected_paths()
	dir_edit.text = "res://gads_procedural"
	if not selected.is_empty():
		dir_edit.text = selected[0] if DirAccess.dir_exists_absolute(selected[0]) else selected[0].get_base_dir()
	add_row.call("Folder", dir_edit)
	# The kind's defaults; the depth follows the tile size.
	var apply_kind := func(index: int) -> void:
		var preset: Dictionary = GADSProcedural.PRESETS[kinds[index]]
		scale.value = float((preset["params"] as Dictionary).get("scale", 4))
		depth.value = snappedf(float(preset["depth_m"]) * tile.value * 100.0, 0.1)
		name_edit.text = kinds[index]
	kind.item_selected.connect(apply_kind)
	tile.value_changed.connect(func(_v: float) -> void: apply_kind.call(kind.selected))
	apply_kind.call(0)
	dialog.confirmed.connect(func() -> void:
		var options := {
			"size": [256, 512, 1024, 2048][size.selected],
			"params": {"seed": int(seed_spin.value), "scale": scale.value},
			"tile_m": Vector2(tile.value, tile.value),
			"depth_m": depth.value / 100.0,
			"mapping": mapping.selected,
		}
		var file_name := name_edit.text.strip_edges().validate_filename()
		generate_procedural_material(kinds[kind.selected], dir_edit.text.strip_edges(), file_name if not file_name.is_empty() else kinds[kind.selected], options)
		dialog.queue_free())
	dialog.canceled.connect(dialog.queue_free)
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered(Vector2i(420, 0))


## Lists the bakes (and collision shapes and sculpt maps) in GADS cache directories that nothing
## uses any more (GADSBakeCache.find_unused) and moves them to the trash when confirmed. Open
## scenes and their undo history keep theirs; save the scenes first to clean what they dropped.
func clean_bake_cache_dialog() -> void:
	var unused := GADSBakeCache.find_unused()
	if unused.is_empty():
		var info := AcceptDialog.new()
		info.title = "Clean GADS Bake Cache"
		info.dialog_text = "No unused bakes: every file in the bake caches is used by a scene, a resource or the open scenes."
		info.confirmed.connect(info.queue_free)
		info.canceled.connect(info.queue_free)
		EditorInterface.get_base_control().add_child(info)
		info.popup_centered()
		return
	var dialog := ConfirmationDialog.new()
	dialog.title = "Clean GADS Bake Cache"
	dialog.ok_button_text = "Move to Trash"
	var box := VBoxContainer.new()
	dialog.add_child(box)
	var label := Label.new()
	label.text = "%d files (%s) are used by no scene or resource and by nothing open:" % [unused.size(), String.humanize_size(GADSBakeCache.total_size(unused))]
	box.add_child(label)
	var list := ItemList.new()
	list.custom_minimum_size = Vector2(560, 240)
	for p in unused:
		list.add_item(p)
	box.add_child(list)
	dialog.confirmed.connect(func() -> void:
		clean_bake_cache(unused)
		dialog.queue_free())
	dialog.canceled.connect(dialog.queue_free)
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered()


## Moves [param paths] (from GADSBakeCache.find_unused) to the trash and updates the FileSystem
## dock. Returns how many were removed.
func clean_bake_cache(paths: PackedStringArray) -> int:
	var removed := GADSBakeCache.remove(paths)
	print("GADS: removed %d unused bake files." % removed)
	EditorInterface.get_resource_filesystem().scan()
	return removed


## Writes the maps of a procedural [param kind] into [param dir] as "<name>_height.exr",
## "_normal.png", "_albedo.png" and "_orm.png" (GADSProcedural.write_texture_set with
## [param options]), imports them and saves the GADS material "<name>_gads.tres" there. Returns
## its path ("" on failure).
func generate_procedural_material(kind: String, dir: String, name: String, options := {}) -> String:
	var fs := EditorInterface.get_resource_filesystem()
	var written := GADSProcedural.write_texture_set(kind, dir, name, options)
	if written.is_empty():
		return ""
	await import_files(PackedStringArray(written.values()))
	var tile: Vector2 = options.get("tile_m", Vector2.ONE)
	var mapping: int = options.get("mapping", GADSMaterials.Mapping.UV)
	var path := dir.path_join("%s_gads.tres" % name)
	var material := GADSTextureSet.create_material(written, {"height_m": GADSProcedural.depth_of(kind, options), "texture_size_m": tile}, mapping,
		GADSMaterials.Quality.POM_SELF_SHADOW, path)
	if material == null or not FileAccess.file_exists(path):
		return ""
	fs.update_file(path)
	print("GADS: generated %s (%s, %d px)" % [path, kind, int(options.get("size", 512))])
	EditorInterface.select_file(path)
	return path


## Imports [param paths] (files just written or changed) and returns once each one is imported:
## registered and re-imported at once in folders the editor knows, found by a scan (which imports
## them) in folders it does not. First waits for any scan or import the editor is running (an
## import cannot start inside another), and never starts one from inside a signal.
func import_files(paths: PackedStringArray) -> void:
	if paths.is_empty():
		return
	var fs := EditorInterface.get_resource_filesystem()
	var tree := Engine.get_main_loop() as SceneTree
	await tree.process_frame
	# Wait until the editor has been idle for half a second (at most 20 s): it starts imports of
	# its own (a texture a preview just drew) a frame after looking idle, and two reimports at once
	# fail ("Task 'reimport' already exists").
	var idle_since := Time.get_ticks_msec()
	var started := idle_since
	while Time.get_ticks_msec() - idle_since < 500 and Time.get_ticks_msec() - started < 20000:
		await tree.process_frame
		if fs.is_scanning() or fs.is_importing():
			idle_since = Time.get_ticks_msec()
	var known := PackedStringArray()
	var unknown := PackedStringArray()
	for path in paths:
		if fs.get_filesystem_path(path.get_base_dir()) != null:
			known.append(path)
		else:
			unknown.append(path)
	if not known.is_empty():
		# Registered and imported in the same frame (the editor would otherwise start importing
		# the new files itself in between).
		for path in known:
			fs.update_file(path)
		fs.reimport_files(known)
	if not unknown.is_empty():
		# A scan registers the folders and imports their files; one that finds the editor busy
		# importing something else may leave them, so scan again (up to three times) until all are.
		var scans := 0
		var next_scan := 0
		for i in 1800:
			if not fs.is_scanning() and not fs.is_importing():
				var left := 0
				for path in unknown:
					left += 0 if is_imported(path) else 1
				if left == 0:
					break
				if i >= next_scan and scans < 3:
					fs.scan()
					scans += 1
					next_scan = i + 120
			await tree.process_frame


## Whether the editor has imported [param path] (its .import file lists the imported files and
## they exist).
static func is_imported(path: String) -> bool:
	var cfg := ConfigFile.new()
	if cfg.load(path + ".import") != OK:
		return false
	var dest: Array = cfg.get_value("deps", "dest_files", [])
	for d: String in dest:
		if not FileAccess.file_exists(d):
			return false
	return not dest.is_empty()


func _handles(object: Object) -> bool:
	return object is GADSMeshInstance3D or object is GADSTerrain3D or PaintInspector.can_paint(object)


## The Sculpt tool (switched on in a GADSMeshInstance3D's or GADSTerrain3D's inspector): left-drag
## in the 3D viewport paints the node's sculpt map (bakes again when the stroke ends) or the
## terrain's heights or layers; the Paint tool (a mesh's inspector) paints vertex colours. Each
## stroke is one undoable action.
func _forward_3d_gui_input(camera: Camera3D, event: InputEvent) -> int:
	var node := GADSSculpt.tool_node
	if node == null or not is_instance_valid(node) or not node.is_inside_tree() or not GADSSculpt.tool_active:
		if not _brush.is_empty():
			_brush = {}
			update_overlays()
		return EditorPlugin.AFTER_GUI_INPUT_PASS
	_end_released_stroke(event)
	var mouse := event as InputEventMouse
	if mouse != null:
		_update_brush(node, camera, mouse.position)
	var button := event as InputEventMouseButton
	if button != null and button.button_index == MOUSE_BUTTON_LEFT:
		if button.pressed:
			if _stroke_node != null:
				end_sculpt_stroke() # its release was missed: a new press starts a new stroke
			if sculpt_at(node, camera.project_ray_origin(button.position), camera.project_ray_normal(button.position)):
				return EditorPlugin.AFTER_GUI_INPUT_STOP
			return EditorPlugin.AFTER_GUI_INPUT_PASS
		if _stroke_node != null:
			end_sculpt_stroke()
			return EditorPlugin.AFTER_GUI_INPUT_STOP
	var motion := event as InputEventMouseMotion
	if motion != null and _stroke_node != null and (motion.button_mask & MOUSE_BUTTON_MASK_LEFT) != 0:
		sculpt_at(node, camera.project_ray_origin(motion.position), camera.project_ray_normal(motion.position))
		return EditorPlugin.AFTER_GUI_INPUT_STOP
	return EditorPlugin.AFTER_GUI_INPUT_PASS


## Ends a stroke whose left-button release happened outside the 3D viewport (it never reached
## [method _forward_3d_gui_input]): the next mouse event there shows the button up. Without this the
## next press continued the old stroke, merging two strokes into one undo step.
func _end_released_stroke(event: InputEvent) -> void:
	var mouse := event as InputEventMouse
	if _stroke_node == null or mouse == null or (mouse.button_mask & MOUSE_BUTTON_MASK_LEFT) != 0:
		return
	var button := event as InputEventMouseButton
	if button != null and button.button_index == MOUSE_BUTTON_LEFT and not button.pressed:
		return # the release itself: handled where it arrives
	end_sculpt_stroke()


## The brush outline under the mouse while the Sculpt tool is on.
func _forward_3d_draw_over_viewport(overlay: Control) -> void:
	if _brush.is_empty() or not GADSSculpt.tool_active or not is_instance_valid(_brush.get("camera")):
		return
	var camera: Camera3D = _brush["camera"]
	var centre: Vector3 = _brush["position"]
	var normal: Vector3 = _brush["normal"]
	var radius: float = _brush["radius"]
	var terrain: GADSTerrain3D = null
	if _brush.has("terrain") and is_instance_valid(_brush["terrain"]):
		terrain = _brush["terrain"]
	var tangent := normal.cross(Vector3.UP if absf(normal.y) < 0.9 else Vector3.RIGHT).normalized()
	var bitangent := normal.cross(tangent)
	var points := PackedVector2Array()
	for i in 49:
		var a := TAU * i / 48.0
		var p := centre + (tangent * cos(a) + bitangent * sin(a)) * radius
		if terrain != null:
			# On a terrain the outline lies on the ground.
			p = centre + Vector3(cos(a), 0.0, sin(a)) * radius
			var h := terrain.get_height(p)
			p.y = h if not is_nan(h) else centre.y
		if camera.is_position_behind(p):
			return
		points.append(camera.unproject_position(p))
	var colors := {GADSSculpt.Mode.RAISE: Color(1.0, 0.75, 0.3), GADSSculpt.Mode.LOWER: Color(0.4, 0.7, 1.0),
		GADSSculpt.Mode.SMOOTH: Color(0.6, 1.0, 0.6), GADSSculpt.Mode.FLATTEN: Color(1.0, 1.0, 1.0)}
	var color: Color = colors.get(GADSSculpt.tool_mode, Color.WHITE)
	if terrain != null and GADSSculpt.tool_paint == TerrainInspector.PAINT_COLOUR:
		color = Color(GADSSculpt.terrain_colour, 1.0) # the tint being painted
	elif terrain != null and GADSSculpt.tool_paint == TerrainInspector.PAINT_WETNESS:
		color = Color(0.3, 0.55, 1.0) # water blue
	elif terrain != null and GADSSculpt.tool_paint >= TerrainInspector.CUT_HOLES:
		color = Color(1.0, 0.2, 0.15) if GADSSculpt.tool_paint == TerrainInspector.CUT_HOLES else Color(0.2, 0.9, 0.9)
	elif terrain != null and GADSSculpt.tool_paint >= 0:
		color = Color(1.0, 0.45, 0.9)
	elif terrain == null and GADSVertexPaint.tool_on:
		color = [Color(1.0, 0.3, 0.3), Color(0.3, 1.0, 0.3), Color(0.4, 0.5, 1.0), Color.WHITE][GADSVertexPaint.tool_channel]
	overlay.draw_polyline(points, color, 2.0, true)
	overlay.draw_circle(camera.unproject_position(centre), 2.5, color)


func _update_brush(target: Node3D, camera: Camera3D, screen: Vector2) -> void:
	var terrain := target as GADSTerrain3D
	if terrain != null:
		var at := terrain.intersect_ray(camera.project_ray_origin(screen), camera.project_ray_normal(screen), 1e6, false)
		if at.is_finite():
			_brush = {"camera": camera, "position": at, "normal": Vector3.UP, "radius": GADSSculpt.terrain_radius, "terrain": terrain}
		else:
			_brush = {}
		update_overlays()
		return
	if target is MeshInstance3D and GADSVertexPaint.tool_on:
		var mi := target as MeshInstance3D
		var local := mi.global_transform.affine_inverse()
		var at := GADSVertexPaint.pick(paint_target(mi), local * camera.project_ray_origin(screen),
			(local.basis * camera.project_ray_normal(screen)).normalized(), _pick_cache)
		if at.is_empty():
			_brush = {}
		else:
			var m := mi.global_transform
			_brush = {"camera": camera, "position": m * (at["position"] as Vector3),
				"normal": (m.basis.inverse().transposed() * (at["normal"] as Vector3)).normalized(), "radius": GADSVertexPaint.tool_radius}
		update_overlays()
		return
	var node := target as GADSMeshInstance3D
	if node == null:
		return
	var to_local := node.global_transform.affine_inverse()
	var hit := GADSSculpt.pick(node.mesh, to_local * camera.project_ray_origin(screen),
		(to_local.basis * camera.project_ray_normal(screen)).normalized(), _pick_cache)
	if hit.is_empty():
		if not _brush.is_empty():
			_brush = {}
			update_overlays()
		return
	var xf := node.global_transform
	_brush = {"camera": camera, "position": xf * (hit["position"] as Vector3),
		"normal": (xf.basis.inverse().transposed() * (hit["normal"] as Vector3)).normalized(), "radius": GADSSculpt.tool_radius}
	update_overlays()


## One dab of the Sculpt tool's brush where the world ray from [param origin] along
## [param direction] meets [param node]'s mesh (starting a stroke if none is in progress). Returns
## whether it hit.
func sculpt_at(target: Node3D, origin: Vector3, direction: Vector3) -> bool:
	if target is GADSTerrain3D:
		return _terrain_dab(target as GADSTerrain3D, origin, direction)
	if target is MeshInstance3D and GADSVertexPaint.tool_on:
		return _paint_dab(target as MeshInstance3D, origin, direction)
	var node := target as GADSMeshInstance3D
	if node == null:
		return false
	var to_local := node.global_transform.affine_inverse()
	var hit := GADSSculpt.pick(node.mesh, to_local * origin, (to_local.basis * direction).normalized(), _pick_cache)
	if hit.is_empty():
		return false
	if _stroke_node == null:
		_stroke_node = node
		_stroke_before = node.get_sculpt_image().duplicate() if node.sculpt_map != null else null
		var img := node.get_sculpt_image()
		var uv: Vector2 = hit["uv"]
		_stroke_flatten = img.get_pixel(clampi(int(uv.x * img.get_width()), 0, img.get_width() - 1), clampi(int(uv.y * img.get_height()), 0, img.get_height() - 1)).r
	# The brush radius is in metres: in uv units through the hit triangle's texel density (and the
	# node's scale).
	var scale := node.global_transform.basis.get_scale()
	var radius_uv := GADSSculpt.tool_radius / maxf((scale.x + scale.y + scale.z) / 3.0, 1e-6) * float(hit["uv_per_m"])
	var amount := GADSSculpt.tool_strength if GADSSculpt.tool_mode in [GADSSculpt.Mode.RAISE, GADSSculpt.Mode.LOWER] else 0.25
	GADSSculpt.dab(node.get_sculpt_image(), hit["uv"], radius_uv, GADSSculpt.tool_mode, amount, _stroke_flatten)
	return true


## One dab on a terrain: its heights (Raise, Lower, Smooth, Flatten) or, with
## GADSSculpt.tool_paint >= 0, its layers (0-2) or holes (TerrainInspector.CUT_HOLES, FILL_HOLES).
func _terrain_dab(terrain: GADSTerrain3D, origin: Vector3, direction: Vector3) -> bool:
	if terrain == _eroding:
		return false # its erosion result would overwrite the stroke
	# The brush lands on the surface as if the holes were closed (Fill Holes needs them).
	var hit := terrain.intersect_ray(origin, direction, 1e6, false)
	if not hit.is_finite():
		return false
	if _stroke_node == null:
		if GADSTerrainEdit.refuses(terrain, "a brush stroke"):
			return true # once per press (motion dabs only continue a stroke): no stroke, no undo step
		_stroke_node = terrain
		var paint := GADSSculpt.tool_paint
		if paint == TerrainInspector.PAINT_COLOUR or paint == TerrainInspector.PAINT_WETNESS:
			_stroke_kind = "surface" # the Colour and Wetness brushes share one RGBA map (Stage 6)
		elif paint >= TerrainInspector.CUT_HOLES:
			_stroke_kind = "holes"
		elif paint >= 0:
			_stroke_kind = "splat"
		else:
			_stroke_kind = "height"
		_stroke_was_editable = _terrain_map(terrain, "editable")
		_stroke_original = terrain.get(_terrain_map(terrain, "property"))
		_stroke_before = terrain.call(_terrain_map(terrain, "getter"))
		_stroke_rect = Rect2i()
		_stroke_flatten = hit.y
	var rect: Rect2i
	if _stroke_kind == "surface":
		if GADSSculpt.tool_paint == TerrainInspector.PAINT_COLOUR:
			rect = terrain.paint_colour(hit, GADSSculpt.terrain_radius, GADSSculpt.terrain_colour, 0.25)
		else:
			rect = terrain.paint_wetness(hit, GADSSculpt.terrain_radius, GADSSculpt.terrain_wetness, 0.25)
	elif _stroke_kind == "holes":
		rect = terrain.cut_holes(hit, GADSSculpt.terrain_radius, GADSSculpt.tool_paint == TerrainInspector.FILL_HOLES)
	elif _stroke_kind == "splat":
		rect = terrain.paint_splatmap(hit, GADSSculpt.terrain_radius, maxi(GADSSculpt.tool_paint, 0), 0.25)
	else:
		var raise := GADSSculpt.tool_mode == GADSSculpt.Mode.RAISE or GADSSculpt.tool_mode == GADSSculpt.Mode.LOWER
		rect = terrain.sculpt(hit, GADSSculpt.terrain_radius, GADSSculpt.tool_mode, GADSSculpt.terrain_strength if raise else 0.25, _stroke_flatten)
	if rect.has_area():
		_stroke_rect = rect if not _stroke_rect.has_area() else _stroke_rect.merge(rect)
	return true


## Ends the stroke in progress: one undoable action, and the node bakes again.
func end_sculpt_stroke() -> void:
	if _stroke_node == null or not is_instance_valid(_stroke_node):
		_reset_stroke()
		return
	if _stroke_node is GADSTerrain3D:
		_end_terrain_stroke(_stroke_node as GADSTerrain3D)
		_reset_stroke()
		return
	if _stroke_kind == "paint":
		_end_paint_stroke(_stroke_node as MeshInstance3D)
		_reset_stroke()
		return
	var node := _stroke_node as GADSMeshInstance3D
	var after := node.get_sculpt_image().duplicate() as Image
	var undo := get_undo_redo()
	undo.create_action("GADS Sculpt", UndoRedo.MERGE_DISABLE, node)
	undo.add_do_method(node, "set_sculpt_image", after)
	undo.add_undo_method(node, "set_sculpt_image", _stroke_before)
	_reset_stroke()
	undo.commit_action()


## A terrain stroke as one action: the edited region before and after (and, on the stroke that
## made a map editable, the map it replaced); the edited maps are saved after it, its undo and redo.
func _end_terrain_stroke(terrain: GADSTerrain3D) -> void:
	terrain.flush_edits()
	if not _stroke_rect.has_area() or _stroke_before == null:
		return
	var now: Image = terrain.call(_terrain_map(terrain, "getter"))
	var after := now.get_region(_stroke_rect)
	var before := _stroke_before.get_region(_stroke_rect)
	var property: String = _terrain_map(terrain, "property")
	var setter: String = _terrain_map(terrain, "setter")
	var undo := get_undo_redo()
	undo.create_action({"splat": "GADS Terrain Paint", "holes": "GADS Terrain Holes", "surface": "GADS Terrain Surface Paint"}.get(_stroke_kind, "GADS Terrain Sculpt"), UndoRedo.MERGE_DISABLE, terrain)
	if not _stroke_was_editable:
		undo.add_do_property(terrain, property, terrain.get(property))
	undo.add_do_method(terrain, setter, _stroke_rect.position, after)
	undo.add_do_method(terrain, "save_edited_maps")
	undo.add_undo_method(terrain, setter, _stroke_rect.position, before)
	if not _stroke_was_editable:
		undo.add_undo_property(terrain, property, _stroke_original)
	undo.add_undo_method(terrain, "save_edited_maps")
	undo.commit_action(false)
	terrain.save_edited_maps()


## The map the terrain stroke in progress edits: its "property", "getter", "setter" names, or
## (for "editable") whether it is an editable map already.
func _terrain_map(terrain: GADSTerrain3D, what: String) -> Variant:
	var names: Dictionary = {
		"height": {"property": "heightmap", "getter": "get_height_image", "setter": "set_height_region", "editable": "is_height_editable"},
		"splat": {"property": "splatmap", "getter": "get_splat_image", "setter": "set_splat_region", "editable": "is_splat_editable"},
		"holes": {"property": "holes", "getter": "get_hole_image", "setter": "set_hole_region", "editable": "is_holes_editable"},
		"surface": {"property": "surfacemap", "getter": "get_surface_image", "setter": "set_surface_region", "editable": "is_surface_editable"},
	}[_stroke_kind]
	return terrain.call(names["editable"]) if what == "editable" else names[what]


## Runs [param edit] (a callable that changes [param terrain]'s heights at once: Generate, Erode)
## as one undoable action named [param action_name]; the heightmap is saved after it.
func edit_terrain_heights(terrain: GADSTerrain3D, action_name: String, edit: Callable) -> void:
	if terrain == _eroding:
		return # the running erosion would overwrite it
	GADSTerrainEdit.run(terrain, action_name, edit, true, false, get_undo_redo())


## Erodes [param terrain] as one undoable action: natively at once, else (GDScript, seconds) on a
## worker thread, applied when done. It runs here, not in the inspector, which is freed whenever
## the selection changes; while it runs the brushes and the other height edits leave that terrain
## alone, so the result overwrites nothing made meanwhile.
func erode_terrain(terrain: GADSTerrain3D, params: Dictionary) -> void:
	if terrain == null or _eroding != null or GADSTerrainEdit.refuses(terrain, "Erode"):
		return
	if GADSProcedural.is_available() and not GADSProcedural.force_gdscript:
		edit_terrain_heights(terrain, "Erode GADS Terrain", func() -> void: terrain.erode(params))
		return
	var height := terrain.get_height_image()
	if height == null:
		return
	if _stroke_node == terrain:
		end_sculpt_stroke()
	var p := terrain.erosion_params(params)
	var result := []
	_eroding = terrain
	GADSTerrainEdit.set_locked(terrain, true) # a road's Apply to Terrain waits for it too
	_erode_task = WorkerThreadPool.add_task(func() -> void: result.append(GADSProcedural.erode_image(height, p)), false, "GADS terrain erosion")
	_finish_erosion(weakref(self), weakref(terrain), _erode_task, result)


## Whether a GDScript erosion is running for [param terrain].
func is_eroding(terrain: GADSTerrain3D) -> bool:
	return terrain != null and terrain == _eroding


## Waits for the erosion task in a static function: a plugin disabled meanwhile (it waited for the
## task in _exit_tree) is not resumed; a terrain freed meanwhile gets nothing.
static func _finish_erosion(plugin_ref: WeakRef, terrain_ref: WeakRef, task: int, result: Array) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	while not WorkerThreadPool.is_task_completed(task):
		await tree.process_frame
	var plugin := plugin_ref.get_ref() as EditorPlugin
	if plugin == null or plugin.get("_erode_task") != task:
		return # disabled, which already waited for the task
	WorkerThreadPool.wait_for_task_completion(task)
	plugin.set("_erode_task", -1)
	plugin.set("_eroding", null)
	var terrain := terrain_ref.get_ref() as GADSTerrain3D
	GADSTerrainEdit.set_locked(terrain, false)
	if terrain != null and terrain.is_inside_tree() and not result.is_empty() and result[0] != null:
		var img: Image = result[0]
		plugin.call("edit_terrain_heights", terrain, "Erode GADS Terrain", func() -> void: terrain.apply_heights(img))


## The mesh the Paint tool paints on [param node]: a GADSMeshInstance3D's source mesh, else its mesh.
static func paint_target(node: MeshInstance3D) -> Mesh:
	return (node as GADSMeshInstance3D).source_mesh if node is GADSMeshInstance3D else node.mesh


## One dab of the Paint tool where the world ray meets [param node]'s mesh (starting a stroke if
## none is in progress). Returns whether it hit.
func _paint_dab(node: MeshInstance3D, origin: Vector3, direction: Vector3) -> bool:
	var to_local := node.global_transform.affine_inverse()
	var hit := GADSVertexPaint.pick(paint_target(node), to_local * origin, (to_local.basis * direction).normalized(), _pick_cache)
	if hit.is_empty() or (_stroke_node == null and not _begin_paint(node)):
		return false
	var scale := node.global_transform.basis.get_scale()
	var radius := GADSVertexPaint.tool_radius / maxf((scale.x + scale.y + scale.z) / 3.0, 1e-6)
	_painter.dab(hit["position"], radius, GADSVertexPaint.tool_mode, GADSVertexPaint.tool_channel, GADSVertexPaint.tool_strength)
	return true


## Starts painting [param node]: on its painted copy (made now, and given to the node, when its
## mesh is not one), remembering the colours and the mesh before.
func _begin_paint(node: MeshInstance3D) -> bool:
	var target := paint_target(node)
	if target == null or target.get_surface_count() == 0:
		return false
	_stroke_node = node
	_stroke_kind = "paint"
	_paint_before_mesh = target
	if not (target.has_meta(GADSVertexPaint.HASH_META) and GADSVertexPaint.is_paintable(target)):
		target = GADSVertexPaint.make_paintable(target)
		node.set("source_mesh" if node is GADSMeshInstance3D else "mesh", target)
	_painter = GADSVertexPaint.new(target as ArrayMesh)
	_paint_before = _painter.get_colors()
	return true


## A Paint stroke (or Fill / Clear) as one action: the colours before and after (and, on the stroke
## that made the painted copy, the node's mesh before); the copy is saved and a baked node bakes
## again, also on its undo and redo.
func _end_paint_stroke(node: MeshInstance3D) -> void:
	var painted := _painter.mesh
	var after := _painter.get_colors()
	var property := "source_mesh" if node is GADSMeshInstance3D else "mesh"
	var undo := get_undo_redo()
	undo.create_action("GADS Paint", UndoRedo.MERGE_DISABLE, node)
	if _paint_before_mesh != painted:
		undo.add_do_property(node, property, painted)
	undo.add_do_method(self, "apply_paint", node, painted, after)
	if _paint_before_mesh != painted:
		undo.add_undo_property(node, property, _paint_before_mesh)
	undo.add_undo_method(self, "apply_paint", node, painted, _paint_before)
	undo.commit_action(false)
	apply_paint(node, painted, after)


## Sets [param painted]'s vertex colours to [param colors] (a Paint stroke, its undo and redo),
## saves it next to the bakes and bakes [param node] again when it is a baked GADSMeshInstance3D.
func apply_paint(node: MeshInstance3D, painted: ArrayMesh, colors: Array) -> void:
	GADSVertexPaint.new(painted).set_colors(colors)
	GADSVertexPaint.update_hash(painted)
	var path := painted.resource_path
	if path.is_empty() or path.contains("::"):
		var dir: String = (node as GADSMeshInstance3D).cache_directory if node is GADSMeshInstance3D else GADSBakeCache.DEFAULT_DIRECTORY
		var stem := String(painted.get_meta(GADSVertexPaint.SOURCE_META, "")).get_slice("::", 0).get_file().get_basename()
		if stem.is_empty():
			stem = String(node.name).to_snake_case()
		stem = stem.validate_filename().replace(" ", "_")
		path = dir.path_join("%s_painted.mesh" % stem)
		var n := 2
		while FileAccess.file_exists(path):
			path = dir.path_join("%s_painted_%d.mesh" % [stem, n])
			n += 1
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	if ResourceSaver.save(painted, path) == OK:
		painted.take_over_path(path)
		EditorInterface.get_resource_filesystem().update_file(path)
	else:
		push_warning("GADS: cannot save the painted mesh to %s; it stays in the scene." % path)
	var baked := node as GADSMeshInstance3D
	if baked != null and baked.baked and baked.is_inside_tree():
		baked.bake_async(false)


## Sets vertex colour [param channel] of [param node]'s painted mesh to [param value] everywhere
## (the Paint tool's Fill and Clear), as one undoable action.
func fill_paint(node: MeshInstance3D, channel: int, value: float) -> void:
	if _stroke_node != null or not _begin_paint(node):
		return
	_painter.fill(channel, value)
	_end_paint_stroke(node)
	_reset_stroke()


func _reset_stroke() -> void:
	_painter = null
	_paint_before = []
	_paint_before_mesh = null
	_stroke_node = null
	_stroke_before = null
	_stroke_kind = ""
	_stroke_original = null
	_stroke_was_editable = true
	_stroke_rect = Rect2i()
	_stroke_flatten = NAN


func validate() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		push_warning("GADS: open a scene first.")
		return
	var issues := GADSValidator.validate(root, true) # also upgrades pre-1.1 layered materials
	GADSValidator.print_report(issues)
	if issues.any(func(i: Dictionary) -> bool: return i.get("fixed", false)):
		EditorInterface.mark_scene_as_unsaved()
