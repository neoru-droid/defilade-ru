# Appended to neoru_loc/ru_patch.gd when building the release.
class TutorialCaptions extends Node:
	const COACH := "res://scripts/ui/coach.gd"
	const LINES := "res://scripts/modes/first_battle_lines.gd"

	var _loc: Node
	var _coach: CanvasLayer
	var _lines: Script
	var _original: Array = []
	var _chunks: Array = []
	var _ru: Dictionary = {}

	static func matches(layer: CanvasLayer) -> bool:
		var script := layer.get_script() as Script
		return (
			script != null and script.resource_path == COACH
			and layer.has_method("set_caption") and layer.has_method("_place_caption")
			and "cap_words" in layer and "cap_chunks" in layer and "cap_t" in layer
		)

	func _init(loc: Node) -> void:
		_loc = loc
		# Run after FirstBattle supplies the frame's words, before the canvas draws.
		process_priority = 100
		process_mode = Node.PROCESS_MODE_ALWAYS

	func _ready() -> void:
		_coach = get_parent() as CanvasLayer
		_lines = _loc._load_script_cached(LINES)
		if _lines == null or not _lines.has_method("placeholder_text") or not _lines.has_method("reading"):
			set_process(false)

	func _process(_delta: float) -> void:
		var words: Array = _coach.cap_words
		if words.is_empty():
			return
		var showing_ru := is_same(words, _ru.get("words"))
		if not is_instance_valid(_loc) or not _loc.is_ru_active():
			if showing_ru:
				_show(_original, _chunks)
			return
		if showing_ru:
			return
		# The coach can receive the same English array on every frame.
		if not is_same(words, _original):
			_original = words
			_chunks = _coach.cap_chunks
			_ru = _translate(words)
		if not _ru.is_empty():
			_show(_ru.words, _ru.chunks)

	func _show(words: Array, chunks: Array) -> void:
		_coach.set_caption(words, chunks, _coach.cap_t)
		_coach._place_caption()

	func _translate(words: Array) -> Dictionary:
		var tokens := PackedStringArray()
		for word in words:
			if not word is Dictionary or not word.has("w"):
				return {}
			tokens.append(word.w)
		var en := " ".join(tokens)
		var ru: String = _loc._native_raw_msgs.get(en, "")
		if ru.is_empty() or ru == en:
			return {}
		# Use the game's font-aware grouping. Scale only the new display data,
		# leaving CoachVoice's original timeline and mission cues untouched.
		var source: Dictionary = _lines.reading(_lines.placeholder_text(en))
		var caption: Dictionary = _lines.reading(_lines.placeholder_text(ru))
		if source.get("duration", 0.0) <= 0.0 or caption.get("duration", 0.0) <= 0.0:
			return {}
		if caption.get("words", []).is_empty() or caption.get("chunks", []).is_empty():
			return {}
		var scale_time: float = source.duration / caption.duration
		for word in caption.words:
			word.t *= scale_time
			word.d *= scale_time
		return {"words": caption.words, "chunks": caption.chunks}
