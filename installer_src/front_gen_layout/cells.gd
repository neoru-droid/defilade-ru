extends "res://scripts/ui/front_gen_view.gd"

var ru_layout_owner: Node

var _ru_rows: Array = []
var _ru_boxes := {}

func _draw() -> void:
	_ru_rows.clear()
	super._draw()
	if _ru_rows.is_empty() or not is_instance_valid(ru_layout_owner) or not ru_layout_owner.is_ru_active():
		return
	var grid: Rect2 = _ru_rows[0][0]
	for row in _ru_rows:
		var box: Rect2 = row[0]
		if box.size.y < 32 or box.size.x < 52:
			return
		grid = grid.merge(box)
	# The native draw pass writes both strings after drawing each pair of arrows.
	# Redraw only the compact grid. The view still owns the hit rectangles.
	var fresh: Rect2 = plate_rect()
	if not grid.encloses(fresh) or grid.position.x < 20 or grid.end.x > size.x + 1:
		return
	if grid.position.is_equal_approx(Vector2(201,68)) and is_equal_approx(grid.size.x,211.0):
		_ru_caption(grid)
	draw_rect(grid.grow_individual(19,5,12,5),Color("121110"))
	for row in _ru_rows:
		_ru_cell(row[0], row[1], row[2], row[3], row[4], row[5])
	_ru_box(fresh,_hover=="new",false)
	_ru_line(ru_layout_owner._ru_font_bold,"ЗАНОВО",fresh.get_center(),fresh.size.x-8,12,Color("eed49a") if _hover=="new" else Color.WHITE)

func _ru_caption(grid: Rect2) -> void:
	var spec = want()
	if spec == null or not spec.has_method("summary"):
		return
	var fields := str(spec.summary()).split(" · ")
	if fields.size() < 3:
		return
	var source := " · ".join(fields.slice(0,4))
	var summary := str(ru_layout_owner._map_caption(source))
	if summary == source:
		return
	var strip := Rect2(grid.position + Vector2(-1,-33),Vector2(grid.size.x+2,20))
	draw_rect(strip,Color("121110"))
	_ru_line(ru_layout_owner._ru_font_reg,summary.to_upper(),strip.get_center(),strip.size.x-4,10,Color("c8c3bb"))

func _arrows(rr: Rect2, label: String, value: String, quiet: bool, on_left: bool, on_right: bool) -> float:
	var split := super._arrows(rr, label, value, quiet, on_left, on_right)
	_ru_rows.append([rr,label,value,quiet,on_left,on_right])
	return split

func _ru_box(rr: Rect2, hover: bool, quiet: bool) -> void:
	var key := int(hover) + 2 * int(quiet)
	if _ru_boxes.has(key):
		draw_style_box(_ru_boxes[key],rr)
		return
	var border := StyleBoxFlat.new()
	border.set_corner_radius_all(4)
	border.set_border_width_all(1)
	border.bg_color = Color("28231c") if hover else Color("171615")
	border.border_color = Color("d3b274") if hover else Color("393737" if quiet else "504d49")
	_ru_boxes[key] = border
	draw_style_box(border,rr)

func _ru_cell(rr: Rect2, label: String, value: String, quiet: bool, on_left: bool, on_right: bool) -> void:
	var normal: Font = ru_layout_owner._ru_font_reg
	var bold: Font = ru_layout_owner._ru_font_bold
	var l := str(ru_layout_owner._translate_string(label)).to_upper()
	var v := str(ru_layout_owner._translate_string(value)).to_upper()
	if label == "GROUND": l = "РЕЛЬЕФ"
	if label == "STARTS":
		l = "СТАРТ"
		if value == "FACING": v = "НАПРОТИВ"
	if label in ["LAKES","RIVERS","CITIES","TOWNS","INDUSTRY"]:
		v = {"ONE":"1","TWO":"2","THREE":"3","FOUR":"4"}.get(value,v)
	var mid := rr.get_center()
	var dim := 0.62 if quiet else 1.0
	_ru_box(rr,on_left or on_right,quiet)
	_ru_line(normal,l,mid + Vector2(0,-7),rr.size.x - 6,10,Color("c8c3bb",dim))
	_ru_line(bold,v,mid + Vector2(0,6),rr.size.x - 17,12,Color("fffaf0",dim))
	for dir in [-1,1]:
		var tip := Vector2(mid.x + dir * (rr.size.x*0.5-4),mid.y+5)
		var hot := on_left if dir==-1 else on_right
		draw_polyline(PackedVector2Array([tip+Vector2(-dir*2.7,-3.3),tip,tip+Vector2(-dir*2.7,3.3)]),Color("ffce79" if hot else "bbb5ab",dim),1.35,true)

func _ru_line(font: Font, text: String, center: Vector2, width: float, px: int, color: Color) -> void:
	var w := font.get_string_size(text,HORIZONTAL_ALIGNMENT_LEFT,-1,px).x
	while w > width and px > 9:
		px -= 1
		w = font.get_string_size(text,HORIZONTAL_ALIGNMENT_LEFT,-1,px).x
	var scale_x := minf(1.0,width / maxf(w,1.0))
	var pos := Vector2(center.x-w*scale_x*0.5,roundf(center.y + (font.get_ascent(px)-font.get_descent(px))*0.5))
	draw_set_transform(pos,0.0,Vector2(scale_x,1.0))
	draw_string(font,Vector2.ZERO,text,HORIZONTAL_ALIGNMENT_LEFT,-1,px,color)
	draw_set_transform(Vector2.ZERO)
