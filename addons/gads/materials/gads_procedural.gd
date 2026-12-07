@tool
class_name GADSProcedural
extends RefCounted
## Relief without texture files: tileable procedural height maps (noise, ridged, billow, rock,
## stones, cracks, bricks, tiles, waves, ripples, craters, scales, dunes) and the maps a material needs from a
## height map (normal, ambient occlusion, curvature, a two-colour albedo, ORM), made by the
## native GADSHeightGenerator in milliseconds (without the native library by [GADSProceduralGD],
## in seconds: the same patterns over a different noise). Use them in memory, or write them as a texture set
## (the editor's Project > Tools > GADS: Generate Procedural Material does).
##
## [codeblock]
## $Wall.material_override = GADSProcedural.create_material("bricks", {"params": {"seed": 3}})
## var height := GADSProcedural.height_image("craters", 1024, {"scale": 6})
## [/codeblock]
##
## Every map tiles: each pattern repeats a whole number of times per tile. The same kind, size,
## seed and parameters give the same map on every machine.

const NATIVE := &"GADSHeightGenerator"

## Per kind: generator parameters, relief depth (m) for a 1 m tile, albedo colours (low, high),
## roughness. Parameters you pass override these.[br]
## Generator parameters: [code]seed[/code], [code]scale[/code] (features per tile),
## [code]octaves[/code], [code]gain[/code], [code]lacunarity[/code], [code]warp[/code] (domain
## warp, in features), [code]width[/code] (gaps, mortar, cracks, in features), [code]bevel[/code]
## (rounding), [code]variation[/code] (height between stones / bricks), [code]aspect[/code]
## (brick length / height), [code]roughness[/code] (fine noise), [code]sharpness[/code] (wave
## crests), [code]count[/code] (craters, ripple centres).
const PRESETS := {
	"noise": {"params": {"scale": 4, "octaves": 6}, "depth_m": 0.02, "colors": [Color(0.3, 0.27, 0.23), Color(0.6, 0.56, 0.5)], "roughness": 0.85},
	"ridged": {"params": {"scale": 3, "octaves": 6}, "depth_m": 0.04, "colors": [Color(0.25, 0.24, 0.23), Color(0.62, 0.6, 0.57)], "roughness": 0.8},
	"billow": {"params": {"scale": 4, "octaves": 5}, "depth_m": 0.03, "colors": [Color(0.28, 0.25, 0.2), Color(0.55, 0.5, 0.42)], "roughness": 0.9},
	"rock": {"params": {"scale": 3, "octaves": 7, "warp": 0.35}, "depth_m": 0.06, "colors": [Color(0.22, 0.21, 0.2), Color(0.58, 0.56, 0.53)], "roughness": 0.8},
	"stones": {"params": {"scale": 6, "width": 0.06, "bevel": 0.3, "variation": 0.35, "roughness": 0.05}, "depth_m": 0.04,
		"colors": [Color(0.18, 0.16, 0.13), Color(0.62, 0.6, 0.56)], "roughness": 0.75},
	"cracks": {"params": {"scale": 5, "width": 0.03, "warp": 0.4, "variation": 0.2, "roughness": 0.08}, "depth_m": 0.015,
		"colors": [Color(0.2, 0.15, 0.1), Color(0.55, 0.45, 0.33)], "roughness": 0.9},
	"bricks": {"params": {"scale": 8, "width": 0.1, "bevel": 0.12, "variation": 0.25, "roughness": 0.04}, "depth_m": 0.02,
		"colors": [Color(0.42, 0.4, 0.37), Color(0.55, 0.24, 0.17)], "roughness": 0.85},
	"tiles": {"params": {"scale": 4, "width": 0.04, "bevel": 0.05, "variation": 0.1, "roughness": 0.02}, "depth_m": 0.008,
		"colors": [Color(0.3, 0.3, 0.3), Color(0.82, 0.8, 0.76)], "roughness": 0.4},
	"waves": {"params": {"scale": 3, "sharpness": 0.4}, "depth_m": 0.03, "colors": [Color(0.55, 0.47, 0.34), Color(0.8, 0.72, 0.56)], "roughness": 0.95},
	"ripples": {"params": {"scale": 3}, "depth_m": 0.01, "colors": [Color(0.5, 0.43, 0.32), Color(0.76, 0.68, 0.53)], "roughness": 0.95},
	"craters": {"params": {"scale": 4, "roughness": 0.06}, "depth_m": 0.05, "colors": [Color(0.24, 0.22, 0.2), Color(0.55, 0.52, 0.48)], "roughness": 0.9},
	"scales": {"params": {"scale": 10, "variation": 0.15, "roughness": 0.02}, "depth_m": 0.008,
		"colors": [Color(0.12, 0.16, 0.1), Color(0.45, 0.55, 0.35)], "roughness": 0.45},
	"dunes": {"params": {"scale": 2, "roughness": 0.02}, "depth_m": 0.08, "colors": [Color(0.62, 0.5, 0.34), Color(0.86, 0.74, 0.55)], "roughness": 0.95},
}


## Generate with the GDScript generator even where the native one is loaded (tests).
static var force_gdscript := false


## Whether the native generator is loaded (the GADS library for this platform). Without it the
## maps and erosion come from [GADSProceduralGD], the same algorithms in GDScript (slower).
static func is_available() -> bool:
	return ClassDB.class_exists(NATIVE)


static func _gen(method: StringName, args: Array) -> Variant:
	if is_available() and not force_gdscript:
		return ClassDB.class_call_static.callv([NATIVE, method] + args)
	match method:
		&"generate":
			return GADSProceduralGD.generate(args[0], args[1], args[2])
		&"normal_map":
			return GADSProceduralGD.normal_map(args[0], args[1], args[2])
		&"ambient_occlusion":
			return GADSProceduralGD.ambient_occlusion(args[0], args[1], args[2], args[3])
		&"curvature":
			return GADSProceduralGD.curvature(args[0], args[1], args[2])
		&"albedo_map":
			return GADSProceduralGD.albedo_map(args[0], args[1], args[2], args[3], args[4], args[5], args[6])
		&"orm_map":
			return GADSProceduralGD.orm_map(args[0], args[1], args[2], args[3])
	return null


## The kinds of height map: noise, ridged, billow, rock, stones, cracks, bricks, tiles, waves,
## ripples, craters, scales (overlapping rows, organic), dunes (sand with wind ripples).
static func get_kinds() -> PackedStringArray:
	return PackedStringArray(PRESETS.keys())


## The generator parameters for [param kind]: its preset's with [param params] on top.
static func params_of(kind: String, params := {}) -> Dictionary:
	var p: Dictionary = (PRESETS.get(kind, {}) as Dictionary).get("params", {}).duplicate()
	p.merge(params, true)
	return p


## A [param size] x [param size] height map (FORMAT_RF, 0..1, 1 = top, no mipmaps) of
## [param kind] with [param params] (see [constant PRESETS]); null when the kind is unknown or the
## native library is missing.
static func height_image(kind: String, size := 512, params := {}) -> Image:
	return _gen(&"generate", [kind, size, _bounded_params(kind, size, params_of(kind, params))])


## The largest [code]scale[/code] (features per tile): beyond it the generators' cell arrays grow
## past reason and (scale^2) overflows a 32-bit int.
const MAX_SCALE := 1024.0
## Spot kinds (craters, ripples) test every spot at every texel: at most this many texel-spot pairs
## (about a few seconds natively), so a large map with many spots does not effectively hang.
const MAX_SPOT_WORK := 2.0e9


## [param p] with [code]scale[/code] and [code]count[/code] kept within what the generators can do
## ([constant MAX_SCALE], [constant MAX_SPOT_WORK]); a warning says what was reduced.
static func _bounded_params(kind: String, size: int, p: Dictionary) -> Dictionary:
	var out := p.duplicate()
	var scale := float(out.get("scale", 1.0))
	if is_nan(scale) or scale > MAX_SCALE:
		push_warning("GADS: procedural %s: scale %s is above %d; using %d." % [kind, scale, MAX_SCALE, MAX_SCALE])
		scale = MAX_SCALE
		out["scale"] = scale
	if kind == "craters" or kind == "ripples":
		var cells := maxi(1, roundi(maxf(scale, 1.0)))
		var count := int(out.get("count", 0))
		var spots := count if count > 0 else (cells if kind == "ripples" else cells * cells / 2 + 1)
		var limit := maxi(1, int(MAX_SPOT_WORK / maxf(float(size) * float(size), 1.0)))
		if spots > limit:
			push_warning("GADS: procedural %s: %d spots on a %d px map is too slow; using %d." % [kind, spots, size, limit])
			out["count"] = limit
	return out


## [method height_image] as a texture for a GADS material: half floats with mipmaps.
static func height_texture(kind: String, size := 512, params := {}) -> ImageTexture:
	var img := height_image(kind, size, params)
	return texture_of(img, true) if img != null else null


## [param height] eroded (FORMAT_RF): water droplets that pick sediment up where they speed up and
## drop it where they slow down (gullies, filled valleys), then material sliding off slopes steeper
## than a talus angle. [param params]: "droplets" (0: no water), "seed", "max_steps", "inertia",
## "capacity", "erosion", "deposition", "evaporation", "gravity", "radius" (texels),
## "thermal_iterations" (0: no sliding), "talus_deg", "thermal_rate", and the scale: "cell_m"
## (metres between texels) and "height_m" (metres per height unit), which make the slopes
## physical; "wrap" for tileable maps. Deterministic.
static func erode_image(height: Image, params := {}) -> Image:
	if height == null:
		return null
	if is_available() and not force_gdscript:
		return ClassDB.class_call_static(NATIVE, &"erode", height, params)
	return GADSProceduralGD.erode(height, params)


## Tangent-space normals (OpenGL convention, as GADS materials read them; RGB8, no mipmaps) of a
## height map whose 0..1 range spans [param depth_m] metres over a tile of [param tile_m].
static func normal_image(height: Image, depth_m: float, tile_m := Vector2.ONE) -> Image:
	if height == null:
		return null
	return _gen(&"normal_map", [height, depth_m, tile_m])


## Ambient occlusion of the relief (FORMAT_RF, 1 = open) from its horizon within
## [param radius_m] (default: four times the depth).
static func ao_image(height: Image, depth_m: float, tile_m := Vector2.ONE, radius_m := -1.0) -> Image:
	if height == null:
		return null
	return _gen(&"ambient_occlusion", [height, depth_m, tile_m, radius_m if radius_m > 0.0 else 4.0 * depth_m])


## Curvature (FORMAT_RF): 0.5 flat, above on crests and edges, below in hollows and cracks;
## [param radius_texels] the scale it looks at.
static func curvature_image(height: Image, radius_texels := 4.0, gain := 4.0) -> Image:
	if height == null:
		return null
	return _gen(&"curvature", [height, radius_texels, gain])


## Albedo (RGB8): [param low] to [param high] by height, darker where occluded and in hollows.
static func albedo_image(height: Image, low: Color, high: Color, ao: Image = null, curvature: Image = null) -> Image:
	if height == null:
		return null
	return _gen(&"albedo_map", [height, low, high, ao, curvature, 0.6, 0.5])


## ORM (RGB8: occlusion, roughness, metallic 0): [param roughness], a little lower on crests and
## higher in hollows.
static func orm_image(ao: Image, curvature: Image, roughness := 0.85) -> Image:
	if ao == null and curvature == null:
		return null
	return _gen(&"orm_map", [ao, curvature, roughness, 0.15])


## The relief depth (m) [method make_maps] uses for [param options]: "depth_m", or the kind's
## depth for a 1 m tile times the tile size.
static func depth_of(kind: String, options := {}) -> float:
	if options.has("depth_m"):
		return float(options["depth_m"])
	var tile: Vector2 = options.get("tile_m", Vector2.ONE)
	return float((PRESETS.get(kind, {}) as Dictionary).get("depth_m", 0.03)) * maxf(tile.x, tile.y)


## The maps of a material from [param kind]: {"height" (RF), "normal", "albedo", "orm" (RGB8),
## "depth_m", "tile_m"}. [param options]: "size" (512), "params", "depth_m" and "colors" (default
## the kind's), "roughness", "tile_m" (Vector2, the metres one repeat covers: 1 m).
static func make_maps(kind: String, options := {}) -> Dictionary:
	var preset: Dictionary = PRESETS.get(kind, {})
	var size := int(options.get("size", 512))
	var tile: Vector2 = options.get("tile_m", Vector2.ONE)
	var depth := depth_of(kind, options)
	var height := height_image(kind, size, options.get("params", {}))
	if height == null:
		return {}
	var ao := ao_image(height, depth, tile)
	var curv := curvature_image(height, maxf(size / 128.0, 2.0))
	var colors: Array = options.get("colors", preset.get("colors", [Color(0.3, 0.3, 0.3), Color(0.7, 0.7, 0.7)]))
	return {
		"height": height,
		"normal": normal_image(height, depth, tile),
		"albedo": albedo_image(height, colors[0], colors[1], ao, curv),
		"orm": orm_image(ao, curv, float(options.get("roughness", preset.get("roughness", 0.85)))),
		"depth_m": depth,
		"tile_m": tile,
	}


## A GADS material of [param kind] with its maps in memory (see [method make_maps] for
## [param options]; also "mapping" ([enum GADSMaterials.Mapping], UV) and "quality"
## ([enum GADSMaterials.Quality], POM with self-shadowing)). World and triplanar mappings use
## the tile as texture size and put the relief above the surface on world-planar ground.
static func create_material(kind: String, options := {}) -> ShaderMaterial:
	var maps := make_maps(kind, options)
	if maps.is_empty():
		return null
	var mapping: int = options.get("mapping", GADSMaterials.Mapping.UV)
	var textures := {
		"height": texture_of(maps["height"], true),
		"normal": texture_of(maps["normal"]),
		"albedo": texture_of(maps["albedo"]),
		"orm": texture_of(maps["orm"]),
	}
	var params := {"height_m": maps["depth_m"], "height_center": 0.0 if mapping == GADSMaterials.Mapping.WORLD else 1.0}
	if mapping != GADSMaterials.Mapping.UV:
		params["texture_size_m"] = maps["tile_m"]
	var material := GADSMaterials.create(mapping, textures, params, options.get("quality", GADSMaterials.Quality.POM_SELF_SHADOW))
	material.resource_name = kind
	return material


## Writes the maps of [param kind] (see [method make_maps]) into [param dir] as a texture set the
## texture-set tools recognise: "<name>_height.exr" (half float), "<name>_normal.png",
## "<name>_albedo.png", "<name>_orm.png", each with import settings (lossless height with
## mipmaps). Returns {role: path}, empty on failure. Import them (the editor does) before use.
static func write_texture_set(kind: String, dir: String, name: String, options := {}) -> Dictionary:
	var maps := make_maps(kind, options)
	if maps.is_empty():
		return {}
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var base := dir.path_join(name)
	var out := {}
	var height := (maps["height"] as Image).duplicate() as Image
	height.convert(Image.FORMAT_RH)
	# grayscale = false keeps the single channel named R (see GADSHeightTools.convert_to_half_exr).
	if height.save_exr(ProjectSettings.globalize_path(base + "_height.exr"), false) != OK:
		push_error("GADS: cannot write %s_height.exr" % base)
		return {}
	GADSHeightTools.write_import(base + "_height.exr")
	out["height"] = base + "_height.exr"
	for role: String in ["normal", "albedo", "orm"]:
		var path := "%s_%s.png" % [base, role]
		if (maps[role] as Image).save_png(ProjectSettings.globalize_path(path)) != OK:
			push_error("GADS: cannot write %s" % path)
			return {}
		GADSTextureSet._write_import(path, role == "normal")
		out[role] = path
	return out


## A texture of [param img] with mipmaps; [param half_float] stores it as half floats (heights).
static func texture_of(img: Image, half_float := false) -> ImageTexture:
	if img == null:
		return null
	var copy := img.duplicate() as Image
	if half_float:
		copy.convert(Image.FORMAT_RH)
	copy.generate_mipmaps()
	return ImageTexture.create_from_image(copy)


