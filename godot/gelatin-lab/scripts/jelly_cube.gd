extends RigidBody3D
## JellyCube — желатиновый куб.
## RigidBody3D отвечает за движение и столкновения, а пружинная решётка на
## вершинах поверхности добавляет «желейность»: сплющивание от ударов,
## инерционную дрожь, растягивание при перетаскивании и плавный возврат формы.
##
## Модель: каждая вершина поверхности имеет смещение off и его скорость
## off_vel. Пружина тянет смещение к нулю, соседи сцеплены между собой
## (бегущие волны), а внешние события (удары, ускорения тела) впрыскивают
## импульсы. Интегрирование — полуявный Эйлер с фиксированным шагом физики
## (1/60 с), параметры подобраны так, чтобы схема была гарантированно
## устойчивой, а величины ограничены клампами.

## Общие параметры желе (один экземпляр на сцену). Настройки-ползунки
## убраны: желе настроено сразу — сочная деформация, реалистичное
## затухание дрожи, минимум нервной мелкой вибрации.
class Params extends RefCounted:
	var wobble_hz := 4.0         # частота собственных колебаний желе, Гц
	var wobble_damping := 0.16   # вязкость: как быстро затухает дрожь
	var squash_gain := 2.2       # сила объёмного сплющивания в точке удара
	var drag_stiff := 10.0       # жёсткость «хватки» мыши
	var bounce := 0.15           # упругость отскока от поверхностей
	var native = null            # JellyMath (GDExtension) или null → чистый GDScript

const FACE_SUBDIV := 4  # разбиение грани решётки: 5x5 вершин на грань
const GRID_N := FACE_SUBDIV + 1  # вершин вдоль ребра куба
const CORNER_R := 0.13   # радиус скругления рёбер и углов (доля от размера)
const FLOOR_EPS := 0.004 # визуальный «пол»: ниже этой высоты меш не заходит
const GRAV := 9.8        # ProjectSettings physics/3d/default_gravity — мера нагрузки опоры
const SAG_PER_G := 0.045 # статическая просадка на единицу нагрузки (доля размера на 1g)
const SAG_MAX := 0.09    # предел просадки (доля размера) — даже под тяжёлой стопкой
const SAG_RATE := 4.5    # скорость нарастания/спада просадки, 1/с (вязкоупругий крип: заметно медленнее упругого отклика)
const SAG_KICK := 26.0   # возвратная волна при снятии нагрузки (масштаб импульса)

# --- нативное ядро (GDExtension JellyMath); null → GDScript-путь ---
var _native = null

var params: Params = null
var size := 1.0
# Мировая высота «визуальной опоры»: ниже неё низ меша не заходит (пол
# песочницы — 0, полотно конвейера — BELT_TOP). Режим конвейера обновляет
# эту высоту каждому кубу каждый тик по аналитическому footprint ленты,
# поэтому желе «едет» на ленте, а не утопает в ней визуально.
var visual_floor := FLOOR_EPS

var kscale: PackedFloat32Array = PackedFloat32Array() # множитель инерционного толчка (из шаблона)
var face_flip := PackedByteArray() # обход вершин по граням (из шаблона)
var face_grid_flat := PackedInt32Array() # 6×GRID_N² — плоская таблица id решётки для нативного меша

# --- пружинная решётка поверхности ---
var vcount := 0
var rest := PackedVector3Array()     # исходные (недеформированные) локальные позиции
var rest_norm := PackedVector3Array()  # аналитические нормали формы покоя
var off := PackedVector3Array()      # текущие смещения вершин
var off_vel := PackedVector3Array()  # скорости смещений
var corner_t := PackedFloat32Array() # «угловатость» вершины (0 центр грани, 1 угол)
var edge_a := PackedInt32Array()
var edge_b := PackedInt32Array()

# --- деформируемый меш ---
var mesh_inst: MeshInstance3D
var inner_inst: MeshInstance3D   # «толща желе»: те же вершины, рисуется изнутри
var arr_mesh: ArrayMesh
var _arrays := []
var _verts := PackedVector3Array()
var _norms := PackedVector3Array()
var tri_idx := PackedInt32Array()   # индексы РЕНДЕР-вершин (с дублями на рёбрах)
var rv_count := 0                   # всего рендер-вершин
var face_grid: Array = []           # 6 граней × PackedInt32Array(GRID_N²) — id вершин решётки
var mesh_dirty := true
var _deforming := false
var _mesh_xform := Transform3D()    # поза тела на момент последней сборки меша

# --- контактная тень на полу (создаётся сиблингом, живёт пока жив куб) ---
var _blob: MeshInstance3D = null
static var _blob_tex: ImageTexture = null

# --- профилирование горячих участков (включает нагрузочный тест) ---
static var profile_on := false
static var prof_integrate_us := 0
static var prof_mesh_us := 0
static var prof_blob_us := 0
static var prof_vfill_us := 0
static var prof_nnorm_us := 0
static var prof_cpp_us := 0
static var prof_loop1_us := 0
static var prof_loop2_us := 0
static var prof_loop3_us := 0

# --- перетаскивание мышью ---
var dragging := false
var grab_local := Vector3.ZERO
var drag_target := Vector3.ZERO

var _prev_lin := Vector3.ZERO
var _prev_ang := Vector3.ZERO

# --- состояние производительности ---
var _lattice_idle := true  # решётка в точном покое: смещения/скорости нулевые и входов нет
var _max_off_sq := 0.0    # максимум |off|² по итогам последнего физшага (для веса сглаживания нормалей)
var _blob_p := Vector3.INF # последняя поза блоб-тени: обновляем только по изменению
var _blob_a := -1.0       # последняя альфа блоб-тени

# --- статическая просадка под весом (вязкоупругий крип) ---
# Желе под нагрузкой не стоит идеальным кубом: оно оседает и растекается у
# опоры. Просадка — ОТДЕЛЬНАЯ от пружинной решётки статическая форма: у
# покоящихся кубов она просто вшита в форму покоя (нулевая стоимость), а при
# изменении нагрузки (приземление, стопка, захват) плавно перестраивается.
var _sag_amt := 0.0            # текущая просадка (абсолют)
var _sag_t := 0.0              # цель просадки
var _sag_bias := 0.0           # насколько просела ОПОРА (куб под нами): весь куб следует за ней
var _sag_bias_t := 0.0
var _sag_axis := Vector3.DOWN  # локальная ось «к опоре» (≈ вниз)
var _sag_norm_sq := 0.0        # масштаб просадки для веса сглаживания нормалей
var _rest_sag: PackedVector3Array  # rest + форма просадки: горячий массив меша
var _hang_amt := 0.0           # провис на весу: вытяжка вниз от точки захвата
var _grav_local := Vector3.DOWN  # локальное направление гравитации (обновляется каждый тик)


# ======================================================================
#  ШАБЛОН ГЕОМЕТРИИ — одна копия на все кубы одного размера
# ======================================================================
# Все кубы одного размера имеют ИДЕНТИЧНЫЕ решётку, рёбра, грани и
# индексный буфер. Строим это один раз и раздаём кубам ссылки: PackedArray
# — copy-on-write, а записи в шаблон нет. Спавн десятков кубов не
# пересчитывает решётку и не плодит копии в памяти.
class Template extends RefCounted:
	var vcount := 0
	var rv_count := 0
	var rest := PackedVector3Array()     # исходные (недеформированные) локальные позиции
	var rest_norm := PackedVector3Array()  # аналитические нормали формы покоя
	var corner_t := PackedFloat32Array() # «угловатость» вершины (0 центр грани, 1 угол)
	var kscale := PackedFloat32Array()   # множитель инерционного толчка: 0.75 + 0.5·corner_t
	var edge_a := PackedInt32Array()
	var edge_b := PackedInt32Array()
	var face_grid: Array = []            # 6 граней × PackedInt32Array(GRID_N²) — id вершин решётки
	var face_grid_flat := PackedInt32Array() # та же таблица одним массивом (нативный меш)
	var face_flip := PackedByteArray()   # 6 флагов обхода вершин грани (нормали всегда наружу)
	var tri_idx := PackedInt32Array()    # индексы РЕНДЕР-вершин (с дублями на рёбрах)


static var _templates := {}
static var _shared_phys: PhysicsMaterial = null

# --- материалы желе: оболочка + нутро, два прохода на куб ---
# Нутро (дальние стенки, blend_mul) умножает фон на цвет пропускания —
# свет проходит сквозь тело и окрашивается им; оболочка (ближние стенки,
# blend_add) только добавляет: дифуз поверхности, свечение нутра, глянцевый
# блик и френелевскую кромку. Вместе — premultiplied-alpha с ЦВЕТНЫМ
# поглощением: сквозь красный куб всё краснеет, а не «молочнеет», и дальний
# куб виден сквозь ближний насыщенным, тонированным цветом ближнего.
# Параметры вынесены в константы: прозрачность и баланс свечения настраиваются
# в одном месте (значения зашиваются в материал при создании куба).
const ABSORB_SHADER := preload("res://shaders/gummy_absorb.gdshader")
const SHELL_SHADER := preload("res://shaders/gummy_shell.gdshader")
const TRANSMIT := 0.78         # доля цвета тела, проходящая сквозь толщу в 1 размер (поглощение «своего» цвета)
const ABSORB_EDGE := 0.80     # доп. степень поглощения к ребру (длиннее путь луча — глубже цвет)
const HAZE := 0.18          # доля цвета тела в диффузном свете поверхности (мутность)
const GLOW := 0.22          # рассеянный свет тела на лицевой грани (светится изнутри, не чернеет в тени)
const GLOW_EDGE := 0.16     # доп. свечение к ребру
const RIM_STRENGTH := 0.28 # белая френелевская кромка (глянец)
const RIM_POWER := 2.5
const GLOSS := 0.10         # шероховатость: острые блики конфеты
const MAX_RANKED := 63      # пар приоритетов на куб: 2×63+1 = 127 (предел Godot)

var shell_mat: ShaderMaterial = null   # оболочка (свой у каждого куба: priority личный)
var inner_mat: ShaderMaterial = null   # нутро
var _rank := -1                        # последний назначенный ранг порядка отрисовки


static func _get_template(s: float) -> Template:
	var t: Template = _templates.get(s)
	if t == null:
		t = Template.new()
		_build_template(t, s)
		_templates[s] = t
	return t


static func make_material(c: Color) -> ShaderMaterial:
	# Материал оболочки для цвета палитры (sRGB). Куб при setup() делает
	# собственную копию (render_priority — личный), поэтому сам материал
	# можно раздать всем кубам этого цвета.
	var m := ShaderMaterial.new()
	m.shader = SHELL_SHADER
	m.set_shader_parameter("body_lin", _linear(c))
	m.set_shader_parameter("haze", HAZE)
	m.set_shader_parameter("glow", GLOW)
	m.set_shader_parameter("glow_edge", GLOW_EDGE)
	m.set_shader_parameter("rim_strength", RIM_STRENGTH)
	m.set_shader_parameter("rim_power", RIM_POWER)
	m.set_shader_parameter("rough", GLOSS)
	return m


static func _linear(c: Color) -> Vector3:
	# Палитра задана в sRGB (как обычные albedo-цвета), шейдеру нужен
	# линейный цвет тела — считаем сами, чтобы Forward+ и Compatibility
	# получили одно и то же значение.
	var l := Color(c.r, c.g, c.b).srgb_to_linear()
	return Vector3(l.r, l.g, l.b)


static func sort_render_order(cubes: Array, cam_pos: Vector3) -> void:
	# Прозрачные объекты Godot сортирует по расстоянию до центров их AABB,
	# а у нутра и оболочки одного куба центр общий: «нутро раньше
	# оболочки» и «дальний куб целиком раньше ближнего» из этой
	# сортировки не получить (нутро всех кубов рисовалось раньше всех
	# оболочек, и свет дальней стенки ближнего куба задушался оболочкой
	# дальнего — блёклая «каша» при перекрытии). render_priority —
	# первичный ключ сортировки (проверено в Forward+ и Compatibility),
	# поэтому порядок назначаем явно: каждый кадр ранжируем кубы по
	# удалённости от камеры и раздаём пары приоритетов: нутро 2r,
	# оболочка 2r+1 (дальний куб — младше). Дальше 63 кубов общий
	# младший ранг — там порядок внутри кластера остаётся движковым.
	var ranked := []
	for c in cubes:
		if not is_instance_valid(c) or c.shell_mat == null:
			continue
		ranked.append([c.global_position.distance_squared_to(cam_pos), c])
	if ranked.is_empty():
		return
	ranked.sort_custom(func(a, b): return a[0] > b[0])
	var base := ranked.size() - MAX_RANKED
	for idx in ranked.size():
		var c = ranked[idx][1]
		var r := clampi(idx - base, 0, MAX_RANKED - 1)
		if r == c._rank:
			continue
		c._rank = r
		c.inner_mat.render_priority = 2 * r
		c.shell_mat.render_priority = 2 * r + 1


func _make_inner(shell: Material) -> ShaderMaterial:
	# Нутро из материала оболочки: тот же линейный цвет тела, свои силы
	# поглощения. Материал личный (priority — личный), кэш не нужен.
	var s := shell as ShaderMaterial
	if s == null:
		return null
	var m := ShaderMaterial.new()
	m.shader = ABSORB_SHADER
	m.set_shader_parameter("body_lin", s.get_shader_parameter("body_lin"))
	m.set_shader_parameter("transmit", TRANSMIT)
	m.set_shader_parameter("absorb_edge", ABSORB_EDGE)
	return m


func setup(p_size: float, mat: Material, p_params: Params) -> void:
	size = p_size
	params = p_params
	_native = p_params.native
	# Геометрия/топология — из общего шаблона (строится один раз на размер).
	var t := _get_template(p_size)
	vcount = t.vcount
	rv_count = t.rv_count
	rest = t.rest
	rest_norm = t.rest_norm
	corner_t = t.corner_t
	kscale = t.kscale
	edge_a = t.edge_a
	edge_b = t.edge_b
	face_grid = t.face_grid
	face_grid_flat = t.face_grid_flat
	face_flip = t.face_flip
	tri_idx = t.tri_idx
	off.resize(vcount)
	off.fill(Vector3.ZERO)
	off_vel.resize(vcount)
	off_vel.fill(Vector3.ZERO)
	# Форма покоя с просадкой — ЛИЧНАЯ копия (rest общий на все кубы этого
	# размера и менять его нельзя): сюда вшивается статическая осадка.
	_rest_sag = rest.duplicate()
	_max_off_sq = 0.0
	_lattice_idle = true
	_build_physics(mat)
	_build_blob()


static func _get_blob_tex() -> ImageTexture:
	# Радиальный градиент (чёрный центр → прозрачный край), создаётся один раз.
	if _blob_tex == null:
		var img := Image.create(128, 128, false, Image.FORMAT_RGBA8)
		for y in 128:
			for x in 128:
				var d := Vector2(x - 63.5, y - 63.5).length() / 64.0
				var a := clampf(1.0 - d, 0.0, 1.0)
				a = a * a * (3.0 - 2.0 * a)
				a = pow(a, 1.15)
				img.set_pixel(x, y, Color(0.0, 0.0, 0.0, a))
		_blob_tex = ImageTexture.create_from_image(img)
	return _blob_tex


func _build_blob() -> void:
	if get_parent() == null:
		return
	_blob = MeshInstance3D.new()
	var q := QuadMesh.new()
	q.size = Vector2.ONE
	var bm := StandardMaterial3D.new()
	bm.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	bm.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	bm.albedo_texture = _get_blob_tex()
	bm.albedo_color = Color(0.04, 0.035, 0.035, 0.55)
	# Тень лежит на полу — рисуется раньше всех кубов (приоритеты кубов
	# начинаются с 0: нутро, 1: оболочка).
	bm.render_priority = -1
	q.material = bm
	_blob.mesh = q
	_blob.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_blob.rotation_degrees = Vector3(-90.0, 0.0, 0.0)
	get_parent().add_child(_blob)
	_update_blob()


func _update_blob() -> void:
	var _t0 := Time.get_ticks_usec() if profile_on else 0
	if _blob == null or not is_instance_valid(_blob):
		return
	var p := global_position
	var h_above := maxf(p.y - size * 0.5 - visual_floor, 0.0)
	var t := clampf(h_above / 3.5, 0.0, 1.0)
	var a := 0.30 + t * 0.20
	# Обновляем только по изменению: тень мягкая и размытая, сдвиг
	# меньше 3 мм и перепад альфы незаметны — зато десятки покоящихся
	# кубов не трогают трансформацию и материал тени каждый кадр.
	if (p - _blob_p).length_squared() < 0.000009 and a == _blob_a:
		if profile_on:
			prof_blob_us += Time.get_ticks_usec() - _t0
		return
	_blob_p = p
	_blob_a = a
	# Кубы полупрозрачные, поэтому тень не должна залезать ПОД куб:
	# вплотную к полу она узкая (чуть шире следа куба) и еле заметная —
	# иначе тёмная плашка просвечивала бы сквозь желе и чернила низ.
	# В полёте тень растёт и темнеет — подсказка места приземления.
	var s := size * (1.08 + t * 1.15)
	_blob.scale = Vector3(s, s, 1.0)
	_blob.global_position = Vector3(p.x, visual_floor + 0.002, p.z)
	var mat: StandardMaterial3D = _blob.mesh.material
	mat.albedo_color = Color(0.04, 0.035, 0.035, a)
	if profile_on:
		prof_blob_us += Time.get_ticks_usec() - _t0


func _exit_tree() -> void:
	if _blob != null and is_instance_valid(_blob):
		_blob.queue_free()
		_blob = null


static func _build_template(t: Template, s: float) -> void:
	var n := FACE_SUBDIV + 1
	var hb := s * 0.5
	var rr := s * CORNER_R   # радиус фаски
	var h := hb - rr         # половина плоской части грани
	var hmin := Vector3(-h, -h, -h)
	var hmax := Vector3(h, h, h)
	# Неравномерная сетка вдоль каждой оси: средние кольца сидят на
	# плоской части грани (включая её край при ±h), крайние кольца — на
	# фаске. Грань остаётся плоской до самого ребра, а фаска получает
	# собственные вершины для честной кривизны.
	var axis_c := PackedFloat32Array()
	axis_c.resize(n)
	for i in n:
		var u := float(i) / float(FACE_SUBDIV) * 2.0 - 1.0
		var au := absf(u)
		if au <= 0.5:
			axis_c[i] = u * 2.0 * h
		else:
			axis_c[i] = signf(u) * (h + (au - 0.5) * 2.0 * rr)
	var lut := PackedInt32Array()
	lut.resize(n * n * n)
	lut.fill(-1)
	t.rest.resize(0)
	t.rest_norm.resize(0)
	t.corner_t.resize(0)
	var vid := 0
	# Вершины решётки лежат на поверхности СКРУГЛЁННОГО куба: точка
	# «резкого» куба p0 проецируется на внутренний остов (клампы ±h) и
	# выносится наружу на радиус фаски в направлении к p0. Центры граней
	# остаются идеально плоскими, рёбра получают цилиндрическую фаску,
	# углы — сферическую. rest_norm — точная аналитическая нормаль
	# (у граней осевая, у фасок диагональная). corner_t («угловатость»)
	# нужна физике дрожи: углы и рёбра колышутся сильнее центра граней.
	for z in n:
		for y in n:
			for x in n:
				var on_surf := x == 0 or x == n - 1 or y == 0 or y == n - 1 or z == 0 or z == n - 1
				if on_surf:
					var p0 := Vector3(axis_c[x], axis_c[y], axis_c[z])
					var d := p0.normalized()
					var l1 := absf(d.x) + absf(d.y) + absf(d.z)
					var ct := clampf((l1 - 1.0) / (sqrt(3.0) - 1.0), 0.0, 1.0)
					var c := p0.clamp(hmin, hmax)
					var nrm: Vector3 = (p0 - c).normalized()
					t.rest.push_back(c + nrm * rr)
					t.rest_norm.push_back(nrm)
					t.corner_t.push_back(ct)
					lut[x + y * n + z * n * n] = vid
					vid += 1
	t.vcount = vid
	# Множитель инерционного толчка преждевременно вынесен из горячего
	# цикла (0.75 + 0.5·corner_t). float32: в Vector3-операциях скаляр
	# всё равно приводится к float, так что значение то же, а чтение из
	# PackedFloat32Array быстрее распаковки Variant.
	t.kscale.resize(vid)
	for i in vid:
		t.kscale[i] = 0.75 + 0.5 * t.corner_t[i]
	# Рёбра решётки: связь соседних вершин поверхности (для бегущих волн).
	var dirs := [Vector3i(1, 0, 0), Vector3i(0, 1, 0), Vector3i(0, 0, 1)]
	for z in n:
		for y in n:
			for x in n:
				var a := lut[x + y * n + z * n * n]
				if a < 0:
					continue
				for dir: Vector3i in dirs:
					var q := Vector3i(x, y, z) + dir
					if q.x >= n or q.y >= n or q.z >= n:
						continue
					var b := lut[q.x + q.y * n + q.z * n * n]
					if b >= 0:
						t.edge_a.push_back(a)
						t.edge_b.push_back(b)
	# --- рендер-меш: 6 граней с ДУБЛИРОВАННЫМИ вершинами ---
	# Физическая решётка остаётся общей (волны бегают через рёбра), но для
	# картинки каждая грань получает собственные копии вершин: нормали
	# усредняются только внутри своей грани. В покое каждая грань идеально
	# плоская, а рёбра куба — резкие: куб выглядит настоящим кубом, а не
	# «сглаженной подушкой» (раньше общие вершины на рёбрах портили вид
	# под определёнными ракурсами).
	t.rv_count = 6 * GRID_N * GRID_N
	t.face_grid = []
	t.face_grid_flat = PackedInt32Array()
	t.face_grid_flat.resize(t.rv_count)
	t.tri_idx.resize(0)
	t.face_flip.resize(6)
	for axis in 3:
		for side in 2:
			var sgn := -1 if side == 0 else 1
			var u_ax := (axis + 1) % 3
			var v_ax := (axis + 2) % 3
			var fx := (GRID_N - 1) if sgn > 0 else 0
			var ids := PackedInt32Array()
			ids.resize(GRID_N * GRID_N)
			for fv in GRID_N:
				for fu in GRID_N:
					var c := [fx, fx, fx]
					c[u_ax] = fu
					c[v_ax] = fv
					ids[fu + fv * GRID_N] = lut[c[0] + c[1] * GRID_N + c[2] * GRID_N * GRID_N]
			t.face_grid.push_back(ids)
			var face_id := axis * 2 + side
			var base := face_id * GRID_N * GRID_N
			for i2 in GRID_N * GRID_N:
				t.face_grid_flat[base + i2] = ids[i2]
			# автопроверка обхода: нормали всегда наружу
			var p00: Vector3 = t.rest[ids[0]]
			var p10: Vector3 = t.rest[ids[1]]
			var p11: Vector3 = t.rest[ids[GRID_N + 1]]
			var nrm := (p10 - p00).cross(p11 - p00)
			var n_face := Vector3(
					float(sgn) if axis == 0 else 0.0,
					float(sgn) if axis == 1 else 0.0,
					float(sgn) if axis == 2 else 0.0
			)
			var flip := nrm.dot(n_face) < 0.0
			t.face_flip[face_id] = 1 if flip else 0
			for fv in FACE_SUBDIV:
				for fu in FACE_SUBDIV:
					var r0 := base + fu + fv * GRID_N
					var r1 := base + (fu + 1) + fv * GRID_N
					var r2 := base + (fu + 1) + (fv + 1) * GRID_N
					var r3 := base + fu + (fv + 1) * GRID_N
					if flip:
						t.tri_idx.append_array([r0, r2, r1, r0, r3, r2])
					else:
						t.tri_idx.append_array([r0, r1, r2, r0, r2, r3])


func _build_physics(mat: Material) -> void:
	mass = 0.9 * size * size * size
	# Форма столкновений — выпуклая оболочка ровно по визуальной форме куба.
	var shape := ConvexPolygonShape3D.new()
	shape.points = rest
	shape.margin = 0.01
	var cs := CollisionShape3D.new()
	cs.shape = shape
	add_child(cs)

	mesh_inst = MeshInstance3D.new()
	arr_mesh = ArrayMesh.new()
	mesh_inst.mesh = arr_mesh
	# Оболочка — ЛИЧНАЯ копия материала (render_priority у каждого куба
	# свой: порядок отрисовки назначается в sort_render_order).
	shell_mat = (mat.duplicate() as ShaderMaterial) if mat is ShaderMaterial else null
	if shell_mat != null:
		shell_mat.render_priority = 1
		mesh_inst.material_override = shell_mat
	else:
		# материал не желейный (например, от старого кода) — рисуем как есть
		mesh_inst.material_override = mat
	add_child(mesh_inst)

	# Нутро желе: та же геометрия, но рисует только ДАЛЬНИЕ стенки
	# (cull_front) и ТОЛЬКО УМНОЖАЕТ фон на цвет пропускания (blend_mul):
	# свет за кубом проходит сквозь тело и окрашивается им — как через
	# мармелад. Ослабление фона — здесь, поэтому оболочке остаётся лишь
	# добавлять свет (blend_add), и вместе они образуют честную
	# premultiplied-композицию с цветным поглощением. Порядок нутро →
	# оболочка и «дальний куб раньше ближнего» назначается приоритетами
	# (sort_render_order), отсюда корректное перекрытие кубов.
	inner_mat = _make_inner(shell_mat if shell_mat != null else mat)
	inner_inst = MeshInstance3D.new()
	inner_inst.mesh = arr_mesh
	inner_inst.material_override = inner_mat
	inner_inst.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	if inner_mat != null:
		inner_mat.render_priority = 0
	add_child(inner_inst)

	# Один общий физический материал на все кубы (bounce/friction из
	# общих params): 64+ кубов — один ресурс вместо 64 одинаковых.
	if _shared_phys == null:
		_shared_phys = PhysicsMaterial.new()
		_shared_phys.bounce = params.bounce
		_shared_phys.friction = 0.9
	physics_material_override = _shared_phys
	angular_damp = 0.6
	linear_damp = 0.02
	# ВАЖНО: без contact_monitor Godot не заполняет контакты в
	# PhysicsDirectBodyState3D — get_contact_count() всегда ноль, и
	# удары не доходят до желе: сплющивание при плюхе не срабатывало,
	# кубы деформировались только от инерции (вполсилы).
	contact_monitor = true
	max_contacts_reported = 10
	# CCD (speculative contacts) ВЫКЛЮЧЕН: он «размазывал» приземление на
	# 2–4 тика предсказательных контактов — плюх терял силу, а солвер
	# платил за предсказание каждый тик. Туннелирование кубу не грозит:
	# форма 1 м против движения ≤ 0.3 м/тик (нужны ~80 м/с, чтобы
	# проскочить стену), а удар теперь честный — один резкий импульс.
	continuous_cd = false

	_arrays = []
	_arrays.resize(Mesh.ARRAY_MAX)
	_verts.resize(rv_count)
	_norms.resize(rv_count)
	_arrays[Mesh.ARRAY_VERTEX] = _verts
	_arrays[Mesh.ARRAY_NORMAL] = _norms
	_arrays[Mesh.ARRAY_INDEX] = tri_idx
	_update_mesh()
	mesh_dirty = false
	_deforming = false


func set_material(mat: Material) -> void:
	# Смена материала куба: личная копия оболочки + пересборка нутра.
	# Нужна директору скриншотов для детерминированных цветов композиции.
	if mesh_inst == null or inner_inst == null or not (mat is ShaderMaterial):
		return
	shell_mat = mat.duplicate() as ShaderMaterial
	shell_mat.render_priority = (2 * _rank + 1) if _rank >= 0 else 1
	inner_mat = _make_inner(shell_mat)
	if inner_mat != null:
		inner_mat.render_priority = (2 * _rank) if _rank >= 0 else 0
	mesh_inst.material_override = shell_mat
	inner_inst.material_override = inner_mat


func _integrate_forces(state: PhysicsDirectBodyState3D) -> void:
	var _t0 := Time.get_ticks_usec() if profile_on else 0
	if params == null:
		return
	var dt := state.step

	# --- отслеживаем ускорение тела (в локальных осях) ---
	var lin := state.linear_velocity
	var ang := state.angular_velocity
	var inv_dt := 1.0 / maxf(dt, 0.0001)
	var dv_world := lin - _prev_lin
	var a_world := dv_world * inv_dt
	var dv_tick := dv_world.length()  # скачок скорости тела за прошлый тик
	var alpha_world := (ang - _prev_ang) * inv_dt
	_prev_lin = lin
	_prev_ang = ang
	# Базис тела — чистый поворот: транспонирование = точное обращение,
	# но заметно дешевле полного inverse().
	var inv_b := state.transform.basis.transposed()
	_grav_local = inv_b * Vector3.DOWN
	var a_local: Vector3 = (inv_b * a_world).limit_length(60.0)
	var alpha_local: Vector3 = (inv_b * alpha_world).limit_length(40.0)

	# --- перетаскивание: тянем точку захвата к курсору ---
	if dragging:
		var anchor_w: Vector3 = state.transform * grab_local
		var to_target := drag_target - anchor_w
		state.linear_velocity = (to_target * params.drag_stiff).limit_length(16.0)
		state.angular_velocity = state.angular_velocity.lerp(Vector3.ZERO, minf(5.0 * dt, 1.0))

	# --- контакты за ОДИН проход: удар (агрегированный) + опора (вес) ---
	# Два открытия о Godot 4.4, без которых плюх не работает:
	#  1) get_contact_local_position возвращает ГЛОБАЛЬНУЮ позицию
	#     («local» = «на этом теле», не «в локальных координатах»);
	#  2) при ОТСКООКЕ солвер стирает импульс контакта в списке: тик
	#     удара видит Δv тела (полная сила!), но imp = 0 — такие «призраки»
	#     опознаём по нулевому импульсу и берём у них позицию, а силу —
	#     из Δv. Плюх теперь срабатывает ВСЕГДА, а не только когда куб
	#     «прилип» к поверхности дольше тика.
	# Призраки СТАРЫХ столкновений (тело уже уехало) отсекаем дистанцией:
	# их позиция далеко от текущей поверхности куба.
	var excited := false
	var imp_w := 0.0             # суммарный вес центроиды удара
	var imp_pos := Vector3.ZERO  # взвешенная сумма точек удара
	var ghost_n := 0             # призраки отскока (imp=0, позиция жива)
	var support := 0.0
	var sup_sag := 0.0
	var m_inv := 1.0 / maxf(mass, 0.05)
	var hit_gate := dv_tick > (2.5 if dragging else 0.8)
	var near_sq := size * size * 1.44  # контакт «на теле» (|cpos| ≤ ~0.87·size)
	var cc := state.get_contact_count()
	if cc > 0:
		for ci in cc:
			var imp3: Vector3 = state.get_contact_impulse(ci)
			var il := imp3.length()
			var cpos := inv_b * (state.get_contact_local_position(ci) - state.transform.origin)
			if cpos.length_squared() > near_sq:
				continue
			if il > 0.000001:
				if hit_gate and il * m_inv > 0.3:
					imp_w += il
					imp_pos += cpos * il
					excited = true
				elif imp3.y > 0.0:
					support += imp3.y
					# RID коллайдера в объект: у желе-опоры берём
					# её просадку, чтобы сесть на неё без щели.
					var col_id := state.get_contact_collider_id(ci)
					if col_id != 0:
						var col := instance_from_id(col_id)
						if col != null and col.has_method("sag_amt"):
							sup_sag = maxf(sup_sag, col.sag_amt() * 0.9)
				elif hit_gate:
					imp_pos += cpos
					ghost_n += 1
					excited = true
	if excited:
		# Сила удара — скачок скорости тела: импульс = m·Δv, что бы ни
		# стёр солвер. Мягкое насыщение: средние удары линейны,
		# запредельные плавно выходят на плато.
		var mag_sat := 6.0 * tanh(dv_tick / 6.0)
		var cpos_hit := imp_pos / (imp_w + ghost_n)
		if OS.get_environment("GELATIN_DEBUG") != "":
			print("[HIT] dv=%.2f sat=%.2f ghost=%d pos=%s" % [
					dv_tick, mag_sat, ghost_n, cpos_hit.round()])
		_apply_squash(cpos_hit, mag_sat)

	# --- цель статической просадки из меры опоры ---
	_update_sag(inv_b, support, sup_sag, dt)

	# --- параметры пружин ---
	# Частота снижена (5.0 → 4.0 Гц): колебание читается как тяжёлое
	# желе, а не нервная вибрация. Вязкость поднята втрое (0.055 → 0.16):
	# сочная деформация успевает «показать себя» парой волн и быстро
	# гаснет — раньше мелкая дрожь висела секундами.
	var k := TAU * params.wobble_hz
	k *= k
	var damp_c := 2.0 * params.wobble_damping * sqrt(k)
	var damp_f := exp(-damp_c * dt)
	# Сцепление соседей усилено (0.46·k → 0.70·k): удар расходится по
	# всей поверхности волной — деформация выглядит цельной, объёмной,
	# без локальной «ряби».
	var kc := k * 0.70
	var kick := -a_local * (dt * 1.35)
	# Мёртвая зона ускорений: шум покоя (< ~0.9 м/с²) больше не будоражит
	# желе — поверхность в покое идеально неподвижна, дрожь только от
	# реальных событий (удары, полёт, рывки).
	if kick.length_squared() < 0.0004:
		kick = Vector3.ZERO
	var ang_gain := dt * 1.5
	# Драг-возбуждение умеренно усилено (1.9 → 2.2): желе заметно тянется
	# и гнётся от точки захвата, но не «пережимается» до предела клампа —
	# пережатое желе у курсора выглядело острым/рваным.
	var drag_gain := dt * 2.2 if dragging else 0.0
	# «нулевая точка» изгиба при перетаскивании — сама точка захвата:
	# вершины у неё почти неподвижны, дальний край тянется и отстаёт
	var grab_rl := clampf(grab_local.length() / size, 0.0, 0.75) if dragging else 0.0

	# --- БЫСТРЫЙ ПУТЬ: решётка в точном покое и возбуждения нет ---
	# После успокоения смещения/скорости жёстко обнуляются (см. ниже),
	# и если входов нет (удары, драг, инерционные толчки), то полный
	# проход дал бы ровно тот же результат: пружина в нуле не создаёт
	# усилий, сцепление нулей и демпфирование нуля ничего не меняют.
	# Лежащие/спокойно катящиеся кубы больше не платят за решётку.
	var kick_on := kick != Vector3.ZERO
	if _lattice_idle and not _deforming and not excited and not dragging \
				and not kick_on and alpha_local == Vector3.ZERO:
		# Сон разрешаем только при сошедшейся просадке: спящее тело
		# не тикает, и осадка замерла бы на полпути навсегда.
		can_sleep = absf(_sag_t - _sag_amt) < 0.0015 * size \
					and absf(_sag_bias_t - _sag_bias) < 0.0015 * size
		_check_settle_remesh()
		if profile_on:
			prof_integrate_us += Time.get_ticks_usec() - _t0
		return

	var kdt := k * dt
	var kc_dt := kc * dt
	var motion := false

	if _native != null:
		# --- НАТИВНОЕ ЯДРО: пружины + сцепление + интегрирование одним
		# вызовом C++ (GDExtension JellyMath). Порядок операций и
		# точность повторяют GDScript-путь ниже бит-в-бит, поэтому
		# желе ведёт себя и выглядит ровно так же — просто быстрее.
		var mode := 0
		if dragging:
			mode = 4
		elif kick_on and alpha_local != Vector3.ZERO:
			mode = 2
		elif kick_on:
			mode = 1
		elif alpha_local != Vector3.ZERO:
			mode = 3
		var _tn0 := Time.get_ticks_usec() if profile_on else 0
		var r: Dictionary = _native.lattice_tick(
						off, off_vel, kscale, rest, edge_a, edge_b, mode,
						kick, a_local, alpha_local, kdt, ang_gain, drag_gain,
						grab_local, grab_rl, kc_dt, damp_f, dt, size * 0.42, size)
		off = r["off"]
		off_vel = r["vel"]
		_max_off_sq = r["max_off_sq"]
		motion = r["motion"]
		if profile_on:
			prof_loop1_us += Time.get_ticks_usec() - _tn0
	else:
		var off_p := off
		var vel_p := off_vel
		var rest_p := rest
		var ks_p := kscale
		# --- возврат к форме + инерционные толчки ---
		# Цикл разведён на варианты по «включённости» членов: в свободном
		# полёте нет углового толчка (alpha точно ноль — вычислять крест
		# бессмысленно), при контактах нет инерционного, у спящего меша —
		# только пружины. Формулы в точности прежние, меняется лишь то,
		# какие из них фактически считаются.
		var _tl0 := Time.get_ticks_usec() if profile_on else 0
		if dragging:
			for v in vcount:
				var dv := -off_p[v] * kdt
				# при драге общий инерционный сдвиг гасим (×0.3):
				# тело ведёт желе за точку захвата, и гнётся оно
				# (изгиб), а не уезжает целиком
				dv += kick * (ks_p[v] * 0.3)
				# изгиб ОТ ТОЧКИ ЗАХВАТА: расстояние считается от неё,
				# у самого захвата желе почти неподвижно, дальний край
				# сильно отстаёт — как настоящее желе за пинцетом
				var rl := (rest_p[v] - grab_local).length() / size - grab_rl
				rl = maxf(rl, -0.12)
				dv -= a_local * (drag_gain * 4.0 * rl)
				dv -= alpha_local.cross(rest_p[v]) * ang_gain
				vel_p[v] = vel_p[v] + dv
		elif kick_on and alpha_local != Vector3.ZERO:
			for v in vcount:
				var dv := -off_p[v] * kdt
				dv += kick * ks_p[v]
				dv -= alpha_local.cross(rest_p[v]) * ang_gain
				vel_p[v] = vel_p[v] + dv
		elif kick_on:
			for v in vcount:
				var dv := -off_p[v] * kdt
				dv += kick * ks_p[v]
				vel_p[v] = vel_p[v] + dv
		elif alpha_local != Vector3.ZERO:
			for v in vcount:
				var dv := -off_p[v] * kdt
				dv -= alpha_local.cross(rest_p[v]) * ang_gain
				vel_p[v] = vel_p[v] + dv
		else:
			for v in vcount:
				var dv := -off_p[v] * kdt
				vel_p[v] = vel_p[v] + dv
		# --- сцепление соседей: волны по поверхности желе ---
		var _tl1 := Time.get_ticks_usec() if profile_on else 0
		var ea := edge_a
		var eb := edge_b
		var ec := ea.size()
		for e in ec:
			var ia := ea[e]
			var ib := eb[e]
			var d := (off_p[ib] - off_p[ia]) * kc_dt
			vel_p[ia] = vel_p[ia] + d
			vel_p[ib] = vel_p[ib] - d
		# --- демпфирование, интегрирование, защитные клампы ---
		var _tl2 := Time.get_ticks_usec() if profile_on else 0
		# Кламп смещения поднят (0.30 → 0.42 от размера): желе может
		# плюхнуться по-настоящему глубоко — «блин» об пол, тянущийся
		# шлейф при рывке — и при этом гарантированно без разрывов.
		# Здесь length_squared считается ОДИН раз на вектор: раньше
		# limit_length внутри делал sqrt всегда, а порог движения
		# пересчитывал квадраты заново. Клампы включаются редко —
		# и тогда делят/масштабируют ровно как limit_length.
		var max_off_sq := 0.0
		var off_lim := size * 0.42
		var off_lim_sq := off_lim * off_lim
		for v in vcount:
			var ov := vel_p[v] * damp_f
			var ols := ov.length_squared()
			if ols > 484.0:  # 22.0² — предел скорости смещений
				ov = ov * (22.0 / sqrt(ols))
			vel_p[v] = ov
			var no := off_p[v] + ov * dt
			var nls := no.length_squared()
			if nls > off_lim_sq:
				no = no * (off_lim / sqrt(nls))
				nls = no.length_squared()
			off_p[v] = no
			if nls > max_off_sq:
				max_off_sq = nls
			if nls > 0.000009 or ols > 0.0009:
				motion = true
		_max_off_sq = max_off_sq
		if profile_on:
			prof_loop1_us += _tl1 - _tl0
			prof_loop2_us += _tl2 - _tl1
			prof_loop3_us += Time.get_ticks_usec() - _tl2

	# --- активность и «засыпание» деформаций ---
	var active := excited or dragging or kick_on or motion
	_lattice_idle = not active
	if active:
		can_sleep = false
		_deforming = true
		# Меш обновляем на каждом физкадре (60 Гц): раньше полускорость
		# (30 Гц) давала стробоскоп — быструю волну желе картинка
		# «дрожала» сама по себе. Полный кадр — движение плавное.
		# Спокойные кубы сюда не попадают, так что цена только у
		# активно колышущихся.
		mesh_dirty = true
	else:
		can_sleep = absf(_sag_t - _sag_amt) < 0.0015 * size \
					and absf(_sag_bias_t - _sag_bias) < 0.0015 * size
		if _deforming:
			_deforming = false
			for v in vcount:
				off[v] = Vector3.ZERO
				off_vel[v] = Vector3.ZERO
			_max_off_sq = 0.0
			mesh_dirty = true  # финальный возврат к форме покоя (с просадкой)
		else:
			_check_settle_remesh()
	if profile_on:
		prof_integrate_us += Time.get_ticks_usec() - _t0


func _check_settle_remesh() -> void:
	# Тело сдвинулось/повернулось уже ПОСЛЕ последней сборки меша —
	# у пола нельзя оставлять вершины ниже клампа: локальные вершины
	# зажимались под СТАРУЮ позу, в новой позе они могут нырнуть под
	# пол. Поэтому пересобираем, как только поза ушла дальше чем на
	# 0.5 мм (сдвиг вершины при этом ≤ ~0.6 мм — заведомо ниже
	# заметного и выше порога самопроверки). Пока тело окончательно
	# не встало, трансформация меняется и меш додерживается; встало —
	# лишних пересборок нет.
	# (см. _update_mesh: порог отсчитывается от текущей визуальной опоры,
	# чтобы куб на конвейере тоже додерживался при сдвигах позы)
	if global_position.y >= visual_floor + size * 2.5:
		return
	var xf := global_transform
	var mf := _mesh_xform
	var d := xf.origin - mf.origin
	if d.length_squared() > 0.00000025 \
				or (xf.basis.x - mf.basis.x).length_squared() > 0.00000025 \
				or (xf.basis.y - mf.basis.y).length_squared() > 0.00000025 \
				or (xf.basis.z - mf.basis.z).length_squared() > 0.00000025:
		mesh_dirty = true


func _process(_delta: float) -> void:
	if mesh_dirty:
		_update_mesh()
		mesh_dirty = false
	_update_blob()


func _apply_squash(cpos: Vector3, mag: float) -> void:
	# cpos — точка удара в локальных координатах, mag — «скоростной» масштаб.
	# Настоящее желе деформируется ОБЪЁМОМ, а не одной ямкой в точке удара,
	# поэтому деформация собрана из трёх слагаемых:
	#  1) сжатие — чем выше вершина над плоскостью контакта, тем сильнее
	#     её прижимает вниз: куб сплющивается целиком, а не только снизу;
	#  2) растекание — слои у самой плоскости контакта выдавливаются
	#     наружу от оси удара (на вид — сохранение объёма: сверху
	#     сплющили — по бокам раздулось);
	#  3) вдавливание — короткий гауссов «прощелчок» прямо в точке удара.
	var n := -cpos.normalized()   # от точки удара к центру куба
	var g := params.squash_gain * mag
	var r_dent := size * 0.55
	var w_dent := 1.0 / (r_dent * r_dent)
	for v in vcount:
		var d := rest[v] - cpos
		var dn := d.dot(n)                     # высота над плоскостью контакта
		var tang := d - n * dn                 # смещение от оси удара
		var tl := tang.length()
		var squash := -n * (maxf(dn, 0.0) * g * 0.55)
		# «Блин»: слои у плоскости контакта выдавливаются наружу
		# от оси удара — сохранение объёма. Зона растекания широкая
		# (до 1.35 размера), чтобы при плюхе куб заметно растекался
		# в стороны, а не только сжимался.
		var near := clampf(1.0 - dn / (size * 1.35), 0.0, 1.0)
		var spread := (tang / tl) * (g * 1.25 * near) if tl > 0.001 else Vector3.ZERO
		var dent := n * (g * 0.5 * exp(-d.length_squared() * w_dent))
		off_vel[v] = off_vel[v] + squash + spread + dent
	mesh_dirty = true


func _update_sag(inv_b: Basis, support: float, sup_sag: float, dt: float) -> void:
	# Статическая просадка (вязкоупругий крип): под постоянной нагрузкой
	# желе оседает — верх куба опускается пропорционально весу сверху,
	# слои у опоры растекаются. Опора меряется контактными импульсами:
	# лежащий куб каждый тик держит свой вес, куб под стопкой — вес всей
	# стопки. Нарастание и спад медленные (крип без колебаний), поэтому
	# идеально спокойный покой остаётся идеально спокойным.
	var sag_t := 0.0
	if support > 0.0 and not dragging:
		var load_g := clampf(support / maxf(dt * mass * GRAV, 0.0001), 0.0, 3.5)
		sag_t = minf(load_g * SAG_PER_G, SAG_MAX) * size
	# Мгновенная разгрузка (куб схватили, верх стопки утащили) — желе
	# мягко отпружинивает: короткий возвратный толчок, дальше обычная
	# затухающая волна решётки.
	if sag_t < _sag_t - 0.006 * size and _sag_amt > 0.01 * size and _lattice_idle:
		if OS.get_environment("GELATIN_DEBUG") != "":
			print("[SAG] unload: sag_t %.3f -> %.3f amt=%.3f support=%.4f" % [_sag_t, sag_t, _sag_amt, support])
		_apply_sag_kick(_sag_t - sag_t)
	_sag_t = sag_t
	# Ось к опоре — «вниз» в локальных осях (при перекатывании плавно
	# доворачивается вместе с телом).
	var ax_t := _sag_axis
	if sag_t > 0.0:
		ax_t = (inv_b * Vector3.DOWN).normalized()
	var ax_prev := _sag_axis
	_sag_axis = _sag_axis.slerp(ax_t, minf(10.0 * dt, 1.0)).normalized()
	# Опора просела — весь куб следует за ней: стопки сжимаются по-настоящему,
	# куб к кубу, без висящей в воздухе «щели» между желе.
	var bias_prev := _sag_bias
	_sag_bias_t = 0.0 if dragging else sup_sag
	_sag_bias += (_sag_bias_t - _sag_bias) * minf(SAG_RATE * 1.2 * dt, 1.0)
	var amt_prev := _sag_amt
	_sag_amt += (sag_t - _sag_amt) * minf(SAG_RATE * dt, 1.0)
	# Провис на весу: схваченное желе тянется вниз от точки захвата —
	# статическая вытяжка под собственным весом. У опоры желе оседает,
	# на весу — провисает: это две стороны одного и того же креепа.
	# В свободном полёте провиса нет (невесомость) — только в руке.
	var hang_t := 0.0
	if dragging and support < 0.01:
		hang_t = 0.20 * size
	var hang_prev := _hang_amt
	_hang_amt += (hang_t - _hang_amt) * minf(SAG_RATE * dt, 1.0)
	# Перестройка формы — только пока просадка реально меняется:
	# успокоившийся куб не платит ни проходом по вершинам, ни ремешем.
	if absf(_sag_amt - amt_prev) > 0.0006 * size \
				or absf(_sag_bias - bias_prev) > 0.0006 * size \
				or absf(_hang_amt - hang_prev) > 0.0006 * size \
				or (_sag_axis - ax_prev).length_squared() > 0.0004:
		_rebuild_sag()
		mesh_dirty = true


func _apply_sag_kick(drop: float) -> void:
	# Возвратная волна при разгрузке: вершины получают импульс «вверх»
	# пропорционально высоте над опорой — верх отпружинивает сильнее
	# низа, ровно как сжатое желе, с которого сняли груз.
	var n := _sag_axis
	var c := n * (size * 0.5)
	var kk := drop * SAG_KICK / size
	if OS.get_environment("GELATIN_DEBUG") != "":
		print("[SAG] kick drop=%.3f amt=%.3f idle=%s" % [drop, _sag_amt, _lattice_idle])
	for v in vcount:
		var h := (rest[v] - c).dot(-n)
		if h > 0.0:
			off_vel[v] -= n * (h * kk)
	_lattice_idle = false
	_deforming = true
	mesh_dirty = true


func _rebuild_sag() -> void:
	# Форма покоя с просадкой: сжатие вдоль оси опоры (верх оседает
	# пропорционально высоте — как настоящая колонна под нагрузкой),
	# растекание слоёв у плоскости опоры (сохранение объёма) и сдвиг
	# всей формы вниз на просадку опоры (стопки без щелей).
	var amt := _sag_amt
	if _native != null:
		# НАТИВНОЕ ЯДРО: оба прохода (осадка + провис) одним вызовом C++.
		_rest_sag = _native.rebuild_sag(rest, _sag_axis, amt, _sag_bias,
					_hang_amt, _grav_local, grab_local, size)
	else:
		var n := _sag_axis
		var u := -n
		var c := n * (size * 0.5)
		var comp := amt * 0.9 / size
		var spr := amt * 0.55
		var w_near := 1.0 / (size * 1.35)
		var bias := n * _sag_bias
		for v in vcount:
			var d := rest[v] - c
			var h := d.dot(u)
			if h < 0.0:
				h = 0.0
			var p: Vector3 = rest[v] - u * (h * comp) + bias
			var tang := d - u * h
			var tl := tang.length()
			if tl > 0.001 and amt > 0.0:
				var near := 1.0 - h * w_near
				if near < 0.0:
					near = 0.0
				p += (tang / tl) * (spr * near)
			_rest_sag[v] = p
		# Провис на весу: слои ниже точки захвата свисают — чем ниже, тем
		# сильнее; у самого захвата желе почти неподвижно, как в руке.
		# Плюс лёгкое растекание нижних слоёв вширь — сохранение объёма,
		# читается как тяжёлая капля/груша настоящего желе.
		if _hang_amt > 0.0001:
			var g_h := _grav_local.normalized()  # «вниз» в локальных осях
			var stretch := _hang_amt / size
			for v in vcount:
				var dr := rest[v] - grab_local
				var below := dr.dot(g_h)  # насколько вершина НИЖЕ захвата
				var p2: Vector3 = _rest_sag[v]
				if below > 0.0:
					p2 += g_h * (below * stretch)
					var tang_h := dr - g_h * below
					var tlh := tang_h.length()
					if tlh > 0.001:
						p2 += (tang_h / tlh) * (below * stretch * 0.35)
				elif below < 0.0:
					# верхняя половина тоже сползает вниз вдоль граней —
					# желе не держит форму над точкой щипка
					p2 += g_h * (-below * stretch * 0.45)
				_rest_sag[v] = p2
	# Масштаб просадки — вес сглаживания нормалей в _update_mesh.
	if _hang_amt > 0.0001:
		var hs := _hang_amt * 0.6
		_sag_norm_sq = maxf(amt * 0.9 * (amt * 0.9), hs * hs)
	else:
		var sc := amt * 0.9
		_sag_norm_sq = sc * sc


func _update_mesh() -> void:
	# rest_p — форма покоя С просадкой: горячий цикл не отличает её от
	# обычной (статическая осадка уже вшита в массив), поэтому сборка
	# меша не дорожает ни на одну операцию.
	var rest_p := _rest_sag
	var off_p := off
	var rnorm_p := rest_norm
	var verts := _verts
	var norms := _norms
	var per_face := GRID_N * GRID_N
	# Защита от «проваливания» в опору: при сплющивании вершины могли
	# уходить под плоскость опоры — непрозрачная поверхность их срезала,
	# и низ куба темнел. Зажимаем мировую высоту вершин: ниже visual_floor
	# (пол песочницы или полотно конвейера — высоту ведёт режим) визуальный
	# меш не заходит (в локальных координатах через обратную трансформацию,
	# так что работает при любом повороте).
	var xform := global_transform
	var inv_x := xform.affine_inverse()
	var guard := global_position.y < visual_floor + size * 2.5
	var _t0 := Time.get_ticks_usec() if profile_on else 0
	# Смешение нормалей: в покое (смещения ~0) — точные аналитические
	# нормали скруглённой формы: плоские грани + гладкие фаски без шва
	# на рёбрах. При желейных колебаниях — сглаженные по треугольникам
	# (органичная волна). Порог 5% от размера — переход незаметен.
	# Максимум смещений больше не сканируется здесь: физшаг уже
	# посчитал его попутно (та же величина, без второго прохода).
	var calm := _max_off_sq == 0.0 and _sag_norm_sq == 0.0
	# Проверка «guard» инвариантна к циклу — разведены два варианта
	# прохода: у летающих кубов чистое сложение без ветки и без
	# умножений на матрицу (это путь «дождя» из десятков кубов).
	if _native != null:
		# --- НАТИВНЫЙ ПУТЬ: позиции и нормали считаются в C++ (GDExtension
		# JellyMath) и приходят готовыми упакованными массивами. Порядок
		# операций — тот же, что и в GDScript-пути ниже.
		var _tvn := Time.get_ticks_usec() if profile_on else 0
		_verts = _native.mesh_verts(_rest_sag, off, face_grid_flat, xform, inv_x, guard, visual_floor, per_face)
		if profile_on:
			prof_vfill_us += Time.get_ticks_usec() - _tvn
		var _tnn := Time.get_ticks_usec() if profile_on else 0
		if calm:
			_norms = _native.mesh_normals_calm(rest_norm, face_grid_flat, per_face)
		else:
			var w := clampf(sqrt(maxf(_max_off_sq, _sag_norm_sq)) / maxf(size * 0.05, 0.0001), 0.0, 1.0)
			_norms = _native.mesh_normals_smooth(_verts, rest_norm, face_grid_flat, face_flip, w, GRID_N, FACE_SUBDIV, per_face)
		if profile_on:
			prof_nnorm_us += Time.get_ticks_usec() - _tnn
		_arrays[Mesh.ARRAY_VERTEX] = _verts
		_arrays[Mesh.ARRAY_NORMAL] = _norms
	else:
		# --- GDScript-ПУТЬ (fallback): та же математика в интерпретаторе ---
		# Проверка «guard» инвариантна к циклу — разведены два варианта
		# прохода: у летающих кубов чистое сложение без ветки и без
		# умножений на матрицу (это путь «дождя» из десятков кубов).
		if guard:
			var _tv0 := Time.get_ticks_usec() if profile_on else 0
			for f in 6:
				var ids_g: PackedInt32Array = face_grid[f]
				var base_g := f * per_face
				for i in per_face:
					var pnt: Vector3 = rest_p[ids_g[i]] + off_p[ids_g[i]]
					var wp := xform * pnt
					if wp.y < visual_floor:
						wp.y = visual_floor
						pnt = inv_x * wp
					verts[base_g + i] = pnt
			if profile_on:
				prof_vfill_us += Time.get_ticks_usec() - _tv0
		else:
			var _tv1 := Time.get_ticks_usec() if profile_on else 0
			for f in 6:
				var ids_n: PackedInt32Array = face_grid[f]
				var base_n := f * per_face
				for i in per_face:
					verts[base_n + i] = rest_p[ids_n[i]] + off_p[ids_n[i]]
			if profile_on:
				prof_vfill_us += Time.get_ticks_usec() - _tv1
		if calm:
			var _tn0 := Time.get_ticks_usec() if profile_on else 0
			# ПОКОЙ: все смещения точно нулевые, вес сглаживания w = 0 —
			# нормали в точности аналитические. Копируем их напрямую:
			# 192 кросс-произведения по треугольникам дали бы тот же
			# результат. Свежие и успокоившиеся кубы проходят здесь.
			for f in 6:
				var idc: PackedInt32Array = face_grid[f]
				var basec := f * per_face
				for i in per_face:
					norms[basec + i] = rnorm_p[idc[i]]
			if profile_on:
				prof_nnorm_us += Time.get_ticks_usec() - _tn0
		else:
			var _tn1 := Time.get_ticks_usec() if profile_on else 0
			# Накопление нормалей ПО КВАДРАТАМ решётки: два треугольника
		# квада дают те же кросс-произведения, что и раньше (порядок
		# накопления по каждой вершине сохранён), но чтений вершин и
		# операций накопления заметно меньше, чем при обходе
		# индексного буфера по тройкам. Обнуление нормалей — одним
		# C-вызовом fill вместо 150 записей в цикле.
			norms.fill(Vector3.ZERO)
			var w := clampf(sqrt(maxf(_max_off_sq, _sag_norm_sq)) / maxf(size * 0.05, 0.0001), 0.0, 1.0)
			for f in 6:
				var flip := face_flip[f] == 1
				var baseq := f * per_face
				for fv in FACE_SUBDIV:
					var row := baseq + fv * GRID_N
					var row2 := baseq + (fv + 1) * GRID_N
					for fu in FACE_SUBDIV:
						var ia := row + fu
						var ib := row + fu + 1
						var ic := row2 + fu + 1
						var id2 := row2 + fu
						var va := verts[ia]
						var vb := verts[ib]
						var vc := verts[ic]
						var vd := verts[id2]
						var e1 := vb - va
						var e2 := vc - va
						var e3 := vd - va
						var c1 := e1.cross(e2)   # три (r0,r1,r2)
						var c2 := e2.cross(e3)   # три (r0,r2,r3)
						if flip:
							c1 = -c1
							c2 = -c2
						norms[ia] += c1
						norms[ia] += c2
						norms[ib] += c1
						norms[ic] += c1
						norms[ic] += c2
						norms[id2] += c2
			for f in 6:
				var ids2: PackedInt32Array = face_grid[f]
				var base2 := f * per_face
				for i in per_face:
					var g2 := ids2[i]
					var nn: Vector3 = norms[base2 + i]
					var l := nn.length()
					var nrm2: Vector3
					if l > 0.000000001:
						nrm2 = rnorm_p[g2] * (1.0 - w) + (nn / l) * w
					else:
						nrm2 = rnorm_p[g2]
					var nl := nrm2.length()
					if nl > 0.000000001:
						norms[base2 + i] = nrm2 / nl
					else:
						norms[base2 + i] = rnorm_p[g2]
			if profile_on:
				prof_nnorm_us += Time.get_ticks_usec() - _tn1
	var _tc0 := Time.get_ticks_usec() if profile_on else 0
	arr_mesh.clear_surfaces()
	arr_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, _arrays)
	_mesh_xform = global_transform
	if profile_on:
		prof_mesh_us += Time.get_ticks_usec() - _t0
		prof_cpp_us += Time.get_ticks_usec() - _tc0


# ---------- публичный интерфейс ----------

func start_grab(local_point: Vector3) -> void:
	dragging = true
	grab_local = local_point
	drag_target = to_global(local_point)
	can_sleep = false
	sleeping = false


func set_drag_target(p: Vector3) -> void:
	drag_target = p


func end_grab() -> void:
	dragging = false
	can_sleep = true


func hide_blob() -> void:
	# Скрыть контактную тень (момент «пуф»-исчезновения куба на конвейере).
	if _blob != null and is_instance_valid(_blob):
		_blob.visible = false


# ---------- утилиты для самопроверки ----------

func sag_amt() -> float:
	# Текущая статическая просадка (абсолют) — для соседей по стопке:
	# куб сверху должен «сесть» на просадку нашей опоры.
	return _sag_amt


func sag_ratio() -> float:
	# Просадка в долях размера — для самопроверки.
	return _sag_amt / size


func max_offset_ratio() -> float:
	var m := 0.0
	for v in vcount:
		m = maxf(m, off[v].length())
	return m / size


func offsets_ok() -> bool:
	for v in vcount:
		var o := off[v]
		if is_nan(o.x) or is_nan(o.y) or is_nan(o.z):
			return false
		if is_inf(o.x) or is_inf(o.y) or is_inf(o.z):
			return false
	return true
