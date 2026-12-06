@tool
extends EditorInspectorPlugin
## A row at the top of a GADS material's inspector: its mapping, and switches for the quality
## (flat, parallax, parallax with self-shadowing), the depth write and silhouette parallax. Each is
## one undoable change of the variant (the shader) the material uses; its parameters stay. The
## Surface Preset menu sets the displacement of a kind of surface ([GADSSurfacePresets]),
## undoably, keeping the textures and mapping. A layered material also gets slots for its main
## layer's four maps (albedo, normal, ORM, height): the layered variant keeps them in slice 0 of its
## texture arrays rather than as shader parameters of their own, so Godot's own inspector has no
## slots for them. Each change goes through [method GADSMaterials.set_texture], undoable. A layered
## material in the pre-1.1 layout is upgraded when it is inspected.

const QUALITY_LABELS := ["Flat (normal map)", "Parallax", "Parallax + self-shadow"]
const MAPPING_LABELS := ["UV", "World", "Triplanar"]

var undo_redo: EditorUndoRedoManager


func _can_handle(object: Object) -> bool:
	return object is ShaderMaterial and GADSMaterials.is_gads_material(object as ShaderMaterial)


func _parse_begin(object: Object) -> void:
	GADSMaterials.upgrade_layered(object as ShaderMaterial)
	var panel := VariantPanel.new()
	panel.target = object as ShaderMaterial
	panel.undo_redo = undo_redo
	add_custom_control(panel)


class VariantPanel extends VBoxContainer:
	var target: ShaderMaterial
	var undo_redo: EditorUndoRedoManager
	var _quality: OptionButton
	var _depth: CheckBox
	var _silhouette: CheckBox
	## Main-layer map parameter -> its EditorResourcePicker (layered materials only).
	var _maps := {}

	func _ready() -> void:
		var info := GADSMaterials.parse(target.shader)
		var title := Label.new()
		title.text = "GADS target: %s mapping%s" % [MAPPING_LABELS[info["mapping"]], ", layered" if info["layered"] else ""]
		add_child(title)
		var row := HBoxContainer.new()
		add_child(row)
		_quality = OptionButton.new()
		for q in QUALITY_LABELS:
			_quality.add_item(q)
		_quality.tooltip_text = "The variant's quality (a GADSManager switches it at runtime by its preset)."
		_quality.item_selected.connect(func(i: int) -> void: set_quality(i as GADSMaterials.Quality))
		row.add_child(_quality)
		_depth = CheckBox.new()
		_depth.text = "Depth write"
		_depth.tooltip_text = "Write the relief's depth, so props are cut where the relief is (costs early depth testing)."
		_depth.toggled.connect(set_depth_write)
		row.add_child(_depth)
		_silhouette = CheckBox.new()
		_silhouette.text = "Silhouette"
		_silhouette.tooltip_text = "Silhouette parallax for curved props: the relief shows in the outline (UV mapping)."
		_silhouette.toggled.connect(set_silhouette)
		_silhouette.visible = info["mapping"] == GADSMaterials.Mapping.UV and not info["layered"]
		row.add_child(_silhouette)
		var preset := OptionButton.new()
		preset.add_item("Surface Preset...")
		for id in GADSSurfacePresets.ids():
			preset.add_item(GADSSurfacePresets.label(id))
		preset.tooltip_text = "Set how a kind of surface is displaced (depth per metre of texture, inward / outward / both, steps, self-shadow, cavity and edge shading, wetness, roughness), undoable; textures and mapping stay. UV-mapped materials take a 2 m repeat."
		preset.item_selected.connect(func(i: int) -> void:
			if i > 0:
				apply_preset(GADSSurfacePresets.ids()[i - 1])
			preset.select(0))
		row.add_child(preset)
		if info["layered"]:
			_add_main_maps()
		_refresh()

	## Slots for the main layer's maps of a layered material (the variant declares no parameters
	## for them, see GADSMaterials.get_texture / set_texture).
	func _add_main_maps() -> void:
		var heading := Label.new()
		heading.text = "Main layer maps (slice 0 of the layer arrays)"
		add_child(heading)
		for channel: String in GADSMaterials.LAYER_CHANNELS:
			var param: String = GADSMaterials.LAYER_CHANNELS[channel][0]
			var row := HBoxContainer.new()
			var label := Label.new()
			label.text = param.capitalize()
			label.custom_minimum_size.x = 120
			row.add_child(label)
			var picker := EditorResourcePicker.new()
			picker.base_type = "Texture2D"
			picker.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			picker.resource_changed.connect(func(res: Resource) -> void: set_main_map(param, res as Texture2D))
			row.add_child(picker)
			add_child(row)
			_maps[param] = picker

	func _refresh() -> void:
		var info := GADSMaterials.parse(target.shader)
		if info.is_empty():
			return
		_quality.select(info["quality"])
		_depth.set_pressed_no_signal(info["depth_write"] or bool(target.get_meta(&"gads_depth_write", false)))
		_silhouette.set_pressed_no_signal(info["silhouette"] or bool(target.get_meta(&"gads_silhouette", false)))
		for param: String in _maps:
			(_maps[param] as EditorResourcePicker).edited_resource = GADSMaterials.get_texture(target, param)

	## Sets the main layer's [param param] map ("albedo_texture", "normal_texture", "orm_texture",
	## "height_texture") of a layered target to [param texture], rebuilding that layer array
	## (undoable).
	func set_main_map(param: String, texture: Texture2D) -> void:
		var channel := ""
		for c: String in GADSMaterials.LAYER_CHANNELS:
			if GADSMaterials.LAYER_CHANNELS[c][0] == param:
				channel = c
		if channel.is_empty():
			return
		# A pre-1.1 layered material first (not part of the undo): the "before" state must already be
		# in the current layout, so undo never puts empty sources over its old 3-slice arrays.
		GADSMaterials.upgrade_layered(target)
		var before := _map_state(channel, param)
		GADSMaterials.set_texture(target, param, texture)
		var after := _map_state(channel, param)
		if undo_redo != null:
			undo_redo.create_action("Set GADS Main Layer Map", UndoRedo.MERGE_DISABLE, target)
			undo_redo.add_do_method(target, "set_shader_parameter", "layer_" + channel, after[0])
			undo_redo.add_do_method(target, "set_meta", &"gads_layer_sources", after[1])
			undo_redo.add_do_method(target, "set_shader_parameter", param, after[2])
			undo_redo.add_undo_method(target, "set_shader_parameter", "layer_" + channel, before[0])
			undo_redo.add_undo_method(target, "set_meta", &"gads_layer_sources", before[1])
			undo_redo.add_undo_method(target, "set_shader_parameter", param, before[2])
			undo_redo.commit_action(false)
		_refresh()

	## What a main-map change touches: the channel's layer array, the layer sources, the parameter.
	func _map_state(channel: String, param: String) -> Array:
		return [target.get_shader_parameter("layer_" + channel), target.get_meta(&"gads_layer_sources", {}), target.get_shader_parameter(param)]

	## Switches the target to [param quality] (undoable).
	func set_quality(quality: GADSMaterials.Quality) -> void:
		_change("Set GADS Material Quality", func() -> void: GADSMaterials.set_quality(target, quality))

	## Turns the depth write on or off (undoable).
	func set_depth_write(on: bool) -> void:
		_change("Set GADS Depth Write", func() -> void: GADSMaterials.set_depth_write(target, on))

	## Turns silhouette parallax on or off (undoable).
	func set_silhouette(on: bool) -> void:
		_change("Set GADS Silhouette", func() -> void: GADSMaterials.set_silhouette(target, on))

	## Sets the target's displacement to surface preset [param id] (undoable).
	func apply_preset(id: String) -> void:
		var keys := GADSSurfacePresets.params_for(id, GADSSurfacePresets.tile_of(target)).keys()
		var before := {}
		for key: String in keys:
			before[key] = target.get_shader_parameter(key)
		var shader_before := target.shader
		if not GADSSurfacePresets.apply(target, id):
			return
		if undo_redo != null:
			undo_redo.create_action("Apply GADS Surface Preset %s" % GADSSurfacePresets.label(id), UndoRedo.MERGE_DISABLE, target)
			undo_redo.add_do_property(target, "shader", target.shader)
			undo_redo.add_undo_property(target, "shader", shader_before)
			for key: String in keys:
				undo_redo.add_do_method(target, "set_shader_parameter", key, target.get_shader_parameter(key))
				undo_redo.add_undo_method(target, "set_shader_parameter", key, before[key])
			undo_redo.commit_action(false)
		_refresh()

	func _change(action: String, edit: Callable) -> void:
		var before := _state()
		edit.call()
		var after := _state()
		if undo_redo != null and before != after:
			undo_redo.create_action(action, UndoRedo.MERGE_DISABLE, target)
			undo_redo.add_do_property(target, "shader", after[0])
			undo_redo.add_do_method(target, "set_meta", &"gads_depth_write", after[1])
			undo_redo.add_do_method(target, "set_meta", &"gads_silhouette", after[2])
			undo_redo.add_undo_property(target, "shader", before[0])
			undo_redo.add_undo_method(target, "set_meta", &"gads_depth_write", before[1])
			undo_redo.add_undo_method(target, "set_meta", &"gads_silhouette", before[2])
			undo_redo.commit_action(false)
		_refresh()

	## The shader and the switches it remembers for the way back from a flat variant.
	func _state() -> Array:
		return [target.shader, bool(target.get_meta(&"gads_depth_write", false)), bool(target.get_meta(&"gads_silhouette", false))]
