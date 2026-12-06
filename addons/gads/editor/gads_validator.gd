@tool
class_name GADSValidator
extends RefCounted
## Checks a scene for the setup mistakes that break or weaken GADS. Each issue is
## {"level": "error" | "warning" | "info", "message": String} (with "fixed": true when
## [method validate] repaired it).


## The issues of the scene under [param root]. With [param fix] it also repairs what it can: a
## layered material in the pre-1.1 layout is upgraded ([method GADSMaterials.upgrade_layered]) and,
## when it is a file of its own, saved.
static func validate(root: Node, fix := false) -> Array:
	var issues := []
	for name: StringName in GADSGlobals.definitions():
		if not ProjectSettings.has_setting("shader_globals/" + String(name)):
			issues.append(_issue("error", "Shader global '%s' is missing: enable the plugin (it registers them) and reload." % name))
	if ProjectSettings.get_setting("rendering/shading/overrides/force_lambert_over_burley", false):
		issues.append(_issue("warning", "force_lambert_over_burley is on: the self-shadowing variants still light with Burley, as BaseMaterial3D does by default."))
	var managers := root.find_children("*", "GADSManager", true, false)
	if root is GADSManager:
		managers.append(root)
	if managers.is_empty():
		issues.append(_issue("info", "No GADSManager node: materials use the quality in Project Settings > Shader Globals and the variant they were saved with."))
	elif managers.size() > 1:
		issues.append(_issue("warning", "%d GADSManager nodes: they share the same shader globals; keep one." % managers.size()))
	for node in managers:
		var gads := node as GADSManager
		if gads.preset == GADSSettings.Preset.CUSTOM and gads.custom_settings == null:
			issues.append(_issue("warning", "GADSManager %s: preset Custom without custom_settings runs the Medium preset." % gads.name))
	var seen := {}
	var drawing := root.find_children("*", "GeometryInstance3D", true, false) + root.find_children("*", "GridMap", true, false)
	if root is GeometryInstance3D:
		drawing.append(root)
	for node in drawing:
		for m in GADSMaterials.materials_of(node):
			if seen.has(m) or not GADSMaterials.is_gads_material(m):
				continue
			seen[m] = true
			issues.append_array(_check_material(m as ShaderMaterial, node, fix))
		if node is MeshInstance3D:
			issues.append_array(_check_mesh_attributes(node as MeshInstance3D))
	for node in root.find_children("*", "GADSDisplacementField3D", true, false):
		issues.append_array(_check_field(node as GADSDisplacementField3D))
	var deformations := root.find_children("*", "GADSDeformationField", true, false)
	if deformations.size() > 1:
		issues.append(_issue("warning", "%d GADSDeformationField nodes: only one drives the shaders at a time (the last to enter the tree); use one field that follows the player." % deformations.size()))
	var baked_meshes := root.find_children("*", "GADSMeshInstance3D", true, false)
	if root is GADSMeshInstance3D:
		baked_meshes.append(root)
	for node in baked_meshes:
		issues.append_array(_check_baked_mesh(node as GADSMeshInstance3D))
	var terrains := root.find_children("*", "GADSTerrain3D", true, false)
	if root is GADSTerrain3D:
		terrains.append(root)
	for node in terrains:
		issues.append_array(_check_terrain(node as GADSTerrain3D))
	for node in root.find_children("*", "GADSPebbleScatter3D", true, false):
		if not node.get_parent() is GADSDisplacementField3D:
			issues.append(_issue("error", "GADSPebbleScatter3D %s draws nothing: it must be a child of a GADSDisplacementField3D." % node.name))
	for node in root.find_children("*", "GADSReliefCollider3D", true, false):
		issues.append_array(_check_relief_collider(node as GADSReliefCollider3D, root, terrains))
	return issues


static func _check_relief_collider(c: GADSReliefCollider3D, root: Node, terrains: Array) -> Array:
	var out := []
	var source: Node = c.get_node_or_null(c.source) if not c.source.is_empty() else null
	if not c.source.is_empty() and (source == null or not source.has_method(&"get_surface_height")):
		out.append(_issue("error", "GADSReliefCollider3D %s: its source is not a GADSTerrain3D or GADSDisplacementField3D (nothing to sample)." % c.name))
	elif c.source.is_empty() and terrains.is_empty() and root.find_children("*", "GADSDisplacementField3D", true, false).is_empty():
		out.append(_issue("warning", "GADSReliefCollider3D %s: no GADSTerrain3D or GADSDisplacementField3D in the scene to sample (it needs one at runtime)." % c.name))
	if c.collision_layer == 0:
		out.append(_issue("warning", "GADSReliefCollider3D %s: collision_layer is 0, so nothing collides with it; give it a layer that the characters' collision_mask includes." % c.name))
	return out


static func print_report(issues: Array) -> void:
	if issues.is_empty():
		print("GADS: setup OK.")
		return
	for i: Dictionary in issues:
		var line: String = "GADS %s: %s" % [i["level"], i["message"]]
		if i["level"] == "error":
			push_error(line)
		elif i["level"] == "warning":
			push_warning(line)
		else:
			print(line)


static func _issue(level: String, message: String) -> Dictionary:
	return {"level": level, "message": message}


static func _check_material(m: ShaderMaterial, node: Node, fix := false) -> Array:
	var issues := []
	var label := "%s on %s" % [m.resource_name if not m.resource_name.is_empty() else "GADS material", node.name]
	var info := GADSMaterials.parse(m.shader)
	if GADSMaterials.needs_layer_upgrade(m):
		if fix:
			GADSMaterials.upgrade_layered(m)
			var file := m.resource_path if not m.resource_path.is_empty() and not m.resource_path.contains("::") else ""
			var saved := not file.is_empty() and ResourceSaver.save(m, file) == OK
			var issue := _issue("info", "%s: layered material in the pre-1.1 layout (main maps outside its texture arrays) upgraded%s." % [label,
				" and saved to %s" % file if saved else "; save the scene to keep it"])
			issue["fixed"] = true
			issues.append(issue)
		else:
			issues.append(_issue("warning", "%s: layered material in the pre-1.1 layout (main maps outside its texture arrays). It is upgraded when used; run GADS: Validate Setup in the editor to upgrade and save it." % label))
	if info.get("layered", false):
		var sources: Dictionary = m.get_meta(&"gads_layer_sources", {})
		for channel: String in GADSMaterials.LAYER_CHANNELS:
			var list: Array = sources.get(channel, [])
			for i in list.size():
				var tex := list[i] as Texture2D
				if tex != null and maxi(tex.get_width(), tex.get_height()) > GADSMaterials.LAYER_ARRAY_MAX_SIZE:
					issues.append(_issue("warning", "%s: the %s %s map is %dx%d; a layered material's texture arrays are at most %d px, so it is downscaled into them (mips regenerated). Use maps of %d px or less." % [
						label, "main layer's" if i == 0 else "layer %d's" % i, channel, tex.get_width(), tex.get_height(),
						GADSMaterials.LAYER_ARRAY_MAX_SIZE, GADSMaterials.LAYER_ARRAY_MAX_SIZE]))
	var height := GADSMaterials.get_texture(m, "height_texture")
	var vector := m.get_shader_parameter("vector_displacement_texture") as Texture2D if info.get("mapping", -1) == GADSMaterials.Mapping.UV else null
	var vector_on := vector != null and float(GADSMaterials.get_param(m, "vector_displacement_m")) > 0.0
	if vector_on:
		if not node is GADSMeshInstance3D:
			issues.append(_issue("info", "%s: the vector displacement map moves vertices only in a GADSMeshInstance3D bake; %s draws without it." % [label, node.name]))
		var vimg := vector.get_image()
		if vimg != null and vimg.is_compressed():
			issues.append(_issue("warning", "%s: the vector displacement texture is VRAM compressed; block artefacts move the baked surface. Import it lossless." % label))
		elif vimg != null and vimg.get_format() in [Image.FORMAT_RGB8, Image.FORMAT_RGBA8] and bool(GADSMaterials.get_param(m, "vector_displacement_signed")):
			issues.append(_issue("warning", "%s: vector_displacement_signed is on but the texture is 8-bit (0..1): it can only push outwards. Use an EXR / HDR map or turn signed off." % label))
	if height == null and vector_on:
		issues.append(_issue("info", "%s has no height texture: its bake follows the vector map, the parallax fallback draws flat." % label))
	elif height == null:
		issues.append(_issue("warning", "%s has no height texture: it draws flat." % label))
	elif float(GADSMaterials.get_param(m, "height_m")) <= 0.0:
		issues.append(_issue("warning", "%s has height_m 0: it draws flat. Set the relief depth in metres." % label))
	var remap: Vector2 = GADSMaterials.get_param(m, "height_remap")
	if absf(remap.y - remap.x) < 1e-4:
		issues.append(_issue("error", "%s: height_remap %s maps every height to the same value (x and y must differ)." % [label, remap]))
	if height != null:
		var img := height.get_image()
		if img != null and not img.has_mipmaps():
			issues.append(_issue("error", "%s: the height texture has no mipmaps (the march samples the full-size map at every distance: shimmer and cost). Import it with mipmaps (or as GADS Height Map)." % label))
		if img != null and img.get_format() in [Image.FORMAT_L8, Image.FORMAT_R8, Image.FORMAT_RGB8, Image.FORMAT_RGBA8, Image.FORMAT_LA8]:
			issues.append(_issue("info", "%s: 8-bit height texture; fine for small relief, a 16-bit float (EXR) map avoids terracing under self-shadowing (a 16-bit PNG keeps its 16 bits imported as GADS Height Map)." % label))
		if img != null and img.is_compressed():
			issues.append(_issue("warning", "%s: the height texture is VRAM compressed; block artefacts show as relief. Import it lossless (or as GADS Height Map)." % label))
	if float(GADSMaterials.get_param(m, "detail_height_m")) > 0.0 and m.get_shader_parameter("detail_height_texture") == null:
		issues.append(_issue("warning", "%s: detail_height_m is set but there is no detail_height_texture; the relief is only lowered by half of it." % label))
	for key in ["albedo_texture", "normal_texture", "orm_texture", "detail_height_texture", "detail_normal_texture"]:
		var tex := GADSMaterials.get_texture(m, key)
		if tex != null and tex.get_image() != null and not tex.get_image().has_mipmaps():
			issues.append(_issue("warning", "%s: %s has no mipmaps." % [label, key]))
	if info.get("depth_write", false) or m.get_meta(&"gads_depth_write", false):
		issues.append(_issue("info", "%s writes depth: its march runs in the depth pre-pass too and early-Z is lost (see README)." % label))
	return issues


## A UV-mapped GADS material needs UVs on the surfaces it shades. (Missing tangents cannot be
## told from the mesh: Godot reports and fills in arbitrary ones.) A material that reads vertex
## colours (layer masks, the displacement mask, the effects mask) on a mesh without them reads
## white: worth knowing before painting.
static func _check_mesh_attributes(mi: MeshInstance3D) -> Array:
	var issues := []
	# Primitive meshes always have UVs and tangents; an ArrayMesh says what it has.
	var mesh := mi.mesh as ArrayMesh
	if mesh == null:
		return issues
	for s in mesh.get_surface_count():
		var m := GADSGroundBake.surface_material(mi, s) as ShaderMaterial
		var info := GADSMaterials.parse(m.shader) if m != null else {}
		if info.is_empty():
			continue
		var format: int = mesh.surface_get_format(s)
		if info["mapping"] == GADSMaterials.Mapping.UV and format & Mesh.ARRAY_FORMAT_TEX_UV == 0:
			issues.append(_issue("error", "%s, surface %d: UV-mapped GADS material on a mesh without UVs. Use world-planar or triplanar mapping, or give the mesh UVs." % [mi.name, s]))
		var reads := _vertex_colour_reads(m, info["layered"])
		if not reads.is_empty() and format & Mesh.ARRAY_FORMAT_COLOR == 0:
			issues.append(_issue("info", "%s, surface %d: the material reads vertex colour %s but the mesh has no vertex colours, so it reads 1 everywhere. Paint them with Paint Layers." % [
				mi.name, s, ", ".join(reads)]))
	return issues


## The vertex colour channels [param m] reads, as "R (relief_vertex_mask)" and the like.
static func _vertex_colour_reads(m: ShaderMaterial, layered: bool) -> Array:
	const CHANNELS := ["R", "G", "B", "A"]
	var reads := []
	for key: String in ["relief_vertex_mask", "effects_vertex_mask"]:
		var ch := int(GADSMaterials.get_param(m, key))
		if ch > 0 and ch <= 4:
			reads.append("%s (%s)" % [CHANNELS[ch - 1], key])
	if layered:
		for i in GADSMaterials.LAYERED_LAYERS:
			var ch := int(GADSMaterials.get_layer_param(m, "mask_channel", i))
			if ch >= 0 and ch < 4 and float(GADSMaterials.get_layer_param(m, "amount", i)) > 0.0:
				reads.append("%s (layer %d)" % [CHANNELS[ch], i + 1])
	return reads


static func _check_field(field: GADSDisplacementField3D) -> Array:
	var issues := []
	var label := "GADSDisplacementField3D %s" % field.name
	if field.layers.is_empty():
		issues.append(_issue("error", "%s has no layers." % label))
	elif field.layers.size() > GADSDisplacementField3D.MAX_LAYERS:
		issues.append(_issue("warning", "%s has %d layers; only the first %d are used." % [label, field.layers.size(), GADSDisplacementField3D.MAX_LAYERS]))
	var bake := field.ground_bake
	# A captured bake names the layers it was made for (GADSGroundBake.from_arrays() names none).
	# Only names that are resource paths are stable; layers made in code cannot be compared.
	if bake != null and not bake.layer_names.is_empty():
		var stale := bake.layer_names.size() != field.layers.size()
		for i in mini(bake.layer_names.size(), field.layers.size()):
			var layer := field.layers[i]
			if layer != null and bake.layer_names[i].begins_with("res://") and bake.layer_names[i] != layer.resource_path:
				stale = true
		if stale:
			issues.append(_issue("warning", "%s: its ground bake was made for other layers; bake the ground again." % label))
	for layer in field.layers:
		if layer == null:
			continue
		var info := GADSMaterials.parse(layer.shader)
		if info.is_empty() or info["mapping"] != GADSMaterials.Mapping.WORLD:
			issues.append(_issue("error", "%s: layer %s is not a world-planar GADS material." % [label, layer.resource_name]))
		elif info["layered"]:
			issues.append(_issue("warning", "%s: layer %s is a layered material; the field displaces only its main layer (use one field layer per material layer)." % [label, layer.resource_name]))
		elif not is_zero_approx(float(GADSMaterials.get_param(layer, "height_center"))):
			issues.append(_issue("warning", "%s: layer %s has height_center %.2f; the field's relief sits above the ground (0), so the parallax around it should too." % [label, layer.resource_name, GADSMaterials.get_param(layer, "height_center")]))
	if field.is_inside_tree():
		var ground := GADSGroundBake.collect_ground(field.get_tree(), field.ground_group)
		if field.ground_bake == null and ground.is_empty():
			issues.append(_issue("info", "%s: no meshes in group '%s'; the ground is the flat plane at the field's height." % [label, field.ground_group]))
		var others := {}
		for mi in ground:
			for s in (mi.mesh.get_surface_count() if mi.mesh != null else 0):
				var m := GADSGroundBake.surface_material(mi, s)
				var info := GADSMaterials.parse((m as ShaderMaterial).shader) if m is ShaderMaterial else {}
				if not info.is_empty() and info["mapping"] == GADSMaterials.Mapping.WORLD and GADSGroundBake.layer_index(m, field.layers) < 0:
					others[m] = true
		for m: Material in others:
			issues.append(_issue("info", "%s: ground material %s is not one of its layers, so the field leaves it flat (parallax only). Add it to layers to displace it." % [label, m.resource_name]))
	for k in field.levels - 1:
		var r := field.get_morph_range(k)
		var spacing := field.base_spacing * pow(2.0, k)
		var outer := field.resolution / 2.0 * spacing
		if k > 0 and r.x < sqrt(2.0) * (outer * 0.5 + field.get_snap() * 0.5) - 1e-4:
			issues.append(_issue("warning", "%s: ring %d is too small for its snap step; its morph is abrupt. Raise the resolution." % [label, k]))
	return issues


static func _check_terrain(t: GADSTerrain3D) -> Array:
	var issues := []
	var label := "GADSTerrain3D %s" % t.name
	if t.layers.is_empty() and t.material == null:
		issues.append(_issue("error", "%s has no layers and no material: it draws with the default material." % label))
	if t.layers.size() > GADSTerrain3D.MAX_LAYERS:
		issues.append(_issue("warning", "%s has %d layers; only the first %d are used." % [label, t.layers.size(), GADSTerrain3D.MAX_LAYERS]))
	for i in mini(t.layers.size(), GADSTerrain3D.MAX_LAYERS):
		var layer := t.layers[i]
		var info := GADSMaterials.parse(layer.shader) if layer != null else {}
		if info.is_empty():
			issues.append(_issue("error", "%s: layer %d is not a GADS material." % [label, i]))
		elif info["mapping"] != GADSMaterials.Mapping.WORLD:
			issues.append(_issue("error", "%s: layer %d (%s) is not world-planar; a terrain has no UV layout for it." % [label, i, layer.resource_name]))
		elif info["layered"]:
			issues.append(_issue("warning", "%s: layer %d (%s) is itself layered; only its main layer is used." % [label, i, layer.resource_name]))
		elif t.detail_field and not is_zero_approx(float(GADSMaterials.get_param(layer, "height_center"))):
			issues.append(_issue("warning", "%s: layer %d (%s) has height_center %.2f; the detail field's relief sits above the ground (0), so the parallax should too." % [label, i, layer.resource_name, GADSMaterials.get_param(layer, "height_center")]))
	if t.heightmap == null:
		issues.append(_issue("info", "%s has no heightmap: it is flat." % label))
	if not t.basis.is_equal_approx(Basis.IDENTITY):
		issues.append(_issue("warning", "%s is rotated or scaled: its detail field and deformation work in world space; keep it unrotated and unscaled." % label))
	return issues


static func _check_baked_mesh(mi: GADSMeshInstance3D) -> Array:
	var issues := []
	if not GADSMeshBaker.is_available():
		issues.append(_issue("info", "GADSMeshInstance3D %s: the GADS native library is not loaded on this platform: it bakes with the slower GDScript tessellator (no vector displacement or runtime tessellation)." % mi.name))
	var problem := GADSMeshBaker.check_mesh(mi.source_mesh)
	if not problem.is_empty():
		issues.append(_issue("error", "GADSMeshInstance3D %s cannot be baked: %s." % [mi.name, problem]))
	elif not mi.baked:
		issues.append(_issue("info", "GADSMeshInstance3D %s is not baked: it draws the source mesh with parallax." % mi.name))
	elif mi.is_bake_stale():
		issues.append(_issue("warning", "GADSMeshInstance3D %s: the source, its materials, the bake settings or (world and triplanar mappings) its placement changed since the bake. Bake it again." % mi.name))
	if problem.is_empty() and mi.source_mesh != null and GADSProfiler.mesh_triangles(mi.source_mesh) <= 200000:
		var report := mi.diagnose()
		if report["counts"]["non_manifold"] > 0:
			issues.append(_issue("warning", "GADSMeshInstance3D %s: %d non-manifold edges in the source mesh; displaced, it can tear there (Diagnose in the inspector shows them)." % [mi.name, report["counts"]["non_manifold"]]))
		if report["degenerate"] > 0:
			issues.append(_issue("info", "GADSMeshInstance3D %s: %d degenerate triangles in the source mesh (the bake skips them)." % [mi.name, report["degenerate"]]))
	if mi.baked:
		for m in GADSMeshBaker.resolve_materials(mi, mi.source_mesh):
			if GADSMaterials.is_gads_material(m) and (GADSMaterials.get_param(m, "flow_speed") != Vector2.ZERO
					or float(GADSMaterials.get_param(m, "pulse_amount")) > 0.0):
				issues.append(_issue("info", "GADSMeshInstance3D %s: its material is animated (flow_speed or pulse_amount); the baked geometry keeps the relief at rest, the animation plays in parallax and the near-camera field." % mi.name))
				break
	if mi.stream_bake and mi.geometry_range <= 0.0:
		issues.append(_issue("warning", "GADSMeshInstance3D %s: stream_bake needs a geometry_range; without one the bake loads with the scene." % mi.name))
	elif mi.stream_bake and mi.baked and str(mi.bake_stats.get("path", "")).is_empty():
		issues.append(_issue("warning", "GADSMeshInstance3D %s: stream_bake, but the bake was not saved to a file (cache_directory), so it stays in the scene." % mi.name))
	if mi.baked and mi.bake_stats.get("budget_reached", false):
		issues.append(_issue("info", "GADSMeshInstance3D %s: the triangle budget stopped the bake %.2f mm from the relief (tolerance %.2f mm); raise the quality to follow it closer." % [
			mi.name, float(mi.bake_stats.get("max_error_left", 0.0)) * 1000.0, float(mi.bake_stats.get("error_m", 0.0)) * 1000.0]))
	return issues
