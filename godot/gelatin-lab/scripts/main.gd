extends Node3D
## Gelatin Lab — 3D песочница с желатиновыми кубами.
## Мир, камера, свет, UI и взаимодействие строятся кодом; вся «желейная»
## физика — в scripts/jelly_cube.gd. Вход в игру — через главное меню
## (scenes/menu.tscn): оно передаёт выбранный режим через автозагрузку
## Game (scripts/game.gd); Env-переменные по-прежнему работают для тестов.
## Esc в игре возвращает в меню.

const JellyCube := preload("res://scripts/jelly_cube.gd")
const ConveyorBelt := preload("res://scripts/conveyor.gd")

const ARENA := 11.0       # половина размера площадки (влезает длинный конвейер)
const WALL_H := 12.0      # высота невидимых бортов
const CEIL_Y := 12.2      # невидимый потолок
const STRESS_CUBES := 64  # сколько кубов проверяем в нагрузочном тесте (в игре лимита нет)
const CUBE_SIZE := 1.0    # все кубы одного среднего размера

# --- игровые режимы ---
const MODE_SANDBOX := "sandbox"    # песочница: спавнь и швыряй
const MODE_CONVEYOR := "conveyor"  # конвейер: труба → лента → исчезновение

const PALETTE := [
        Color(0.93, 0.16, 0.30),  # клубника
        Color(0.98, 0.42, 0.60),  # малина
        Color(0.30, 0.78, 0.42),  # лайм
        Color(0.99, 0.72, 0.13),  # лимон
        Color(0.97, 0.45, 0.09),  # апельсин
        Color(0.58, 0.32, 0.86),  # виноград
]

var params = null  # JellyCube.Params
var jellies: Array = []

var camera: Camera3D
var cam_target := Vector3(0.0, 0.9, 0.0)
var cam_yaw := -0.65
var cam_pitch := 0.38
var cam_dist := 9.5

var grabbed = null
var grab_plane: Plane
var orbiting := false
var panning := false
var last_mouse := Vector2.ZERO
var _press_pos := Vector2.ZERO
var _press_time := 0.0
var _press_moved := false

var _mats: Array = []
var _info_label: Label

# --- режимы ---
var mode := MODE_SANDBOX
var conveyor: Node3D = null
var _mode_button: Button = null
var _title_label: Label = null
var _hint_label: Label = null


func _ready() -> void:
        var shot := OS.get_environment("GELATIN_SHOT")
        if shot != "":
                # Режим детерминированных скриншотов: фиксированный seed,
                # без UI, заранее заданная сцена и выход после снимка.
                seed(4242)
        else:
                randomize()
        if OS.get_environment("GELATIN_MODE") == "conveyor":
                mode = MODE_CONVEYOR
        elif Game.start_mode == MODE_CONVEYOR:
                # режим выбрали в главном меню (обычный запуск двойным кликом:
                # env-переменных нет, выбор приезжает через автозагрузку)
                mode = MODE_CONVEYOR
        params = JellyCube.Params.new()
        # Нативное ядро желе (GDExtension JellyMath): если собрано — все
        # горячие циклы (решётка, меш, просадка) считают в C++, иначе игра
        # прозрачно падает на чистый GDScript-путь с той же математикой.
        # GELATIN_FORCE_SCRIPT=1 — принудительный GDScript-путь (A/B-сравнение).
        if ClassDB.class_exists("JellyMath") and OS.get_environment("GELATIN_FORCE_SCRIPT") == "":
                params.native = ClassDB.instantiate("JellyMath")
                print("[NATIVE] JellyMath GDExtension: ON (C++ core)")
        else:
                print("[NATIVE] JellyMath GDExtension: off — GDScript path")
        get_viewport().msaa_3d = Viewport.MSAA_2X
        _build_world()
        if shot != "":
                _run_shot(shot)
                return
        _build_ui()
        if mode == MODE_CONVEYOR:
                _enter_conveyor()
        else:
                # приветственная высадка (все кубы одного среднего размера)
                spawn_cube(Vector3(-1.2, 3.0, 0.4), CUBE_SIZE)
                spawn_cube(Vector3(1.4, 4.2, -0.8), CUBE_SIZE)
                spawn_cube(Vector3(0.1, 5.2, 1.1), CUBE_SIZE)
        if DisplayServer.get_name() == "headless":
                if mode == MODE_CONVEYOR:
                        _run_conveyor_test()
                else:
                        _run_self_test()


# ======================================================================
#  ДЕТЕРМИНИРОВАННЫЕ СКРИНШОТЫ (GELATIN_SHOT=путь.png)
# ======================================================================

func _run_shot(path: String) -> void:
        # Одна и та же сцена → один и тот же кадр: фиксируем тики физики,
        # ждём успокоения, снимаем вьюпорт. Нужно для визуальной регрессии
        # «до/после» оптимизаций: две сборки обязаны дать одинаковый кадр.
        if mode == MODE_CONVEYOR:
                # Конвейер: сцена наполняется сама (пресид + спавнер из трубы),
                # песочные точки не нужны.
                _enter_conveyor()
        else:
                var pts := [
                        Vector3(-2.2, 2.2, -1.4), Vector3(-0.9, 3.4, -0.6), Vector3(0.4, 4.6, 0.9),
                        Vector3(1.8, 2.8, -1.8), Vector3(2.6, 4.0, 0.4), Vector3(-1.6, 4.8, 1.6),
                        Vector3(0.9, 2.0, 2.2), Vector3(-0.3, 5.6, -2.0), Vector3(2.0, 5.2, 1.8),
                        Vector3(-2.6, 3.0, 0.6), Vector3(1.2, 6.0, -0.4), Vector3(0.0, 3.0, 0.0),
                ]
                # GELATIN_SHOT_LAYOUT=overlap — серия перекрывающихся кубов вдоль
                # диагонали взгляда (проверка прозрачности «куб за кубом»);
                # ракурс — GELATIN_CAM="0.9,0.5,0.9,0.785,0.12,5"
                if OS.get_environment("GELATIN_SHOT_LAYOUT") == "overlap":
                        pts = [
                                Vector3(0.0, 0.6, 0.0), Vector3(0.62, 0.6, 0.62), Vector3(1.24, 0.6, 1.24),
                                Vector3(1.86, 0.6, 1.86), Vector3(1.24, 1.6, 1.24), Vector3(-0.9, 2.2, 0.9),
                        ]
                elif OS.get_environment("GELATIN_SHOT_LAYOUT") == "drag":
                        # небольшая «приветственная» куча: первый куб пойдёт за мышью
                        pts = [
                                Vector3(-1.2, 3.0, 0.4), Vector3(1.4, 4.2, -0.8), Vector3(0.1, 5.2, 1.1),
                                Vector3(-0.6, 6.0, -1.6), Vector3(2.4, 3.4, 1.6),
                        ]
                for p in pts:
                        spawn_cube(p, CUBE_SIZE)
        # Даём желе упасть и успокоиться: 420 тиков ≈ 7 с симуляции.
        # GELATIN_SHOT_TICKS — переопределить момент снимка (нужно, например,
        # чтобы снять конвейер в две разные секунды и сверить прокрутку ленты).
        var ticks := 420
        var tenv := OS.get_environment("GELATIN_SHOT_TICKS")
        if tenv != "" and tenv.is_valid_int():
                ticks = int(tenv)
        # GELATIN_CAM="x,y,z,yaw,pitch,dist" — ракурс снимка поверх пресета
        # (для скриншотов сайта: общий план, крупный план трубы и т.п.).
        var cenv := OS.get_environment("GELATIN_CAM")
        if cenv != "":
                var parts := cenv.split(",")
                if parts.size() == 6:
                        cam_target = Vector3(parts[0].to_float(), parts[1].to_float(), parts[2].to_float())
                        cam_yaw = parts[3].to_float()
                        cam_pitch = parts[4].to_float()
                        cam_dist = parts[5].to_float()
                        _update_camera()
        await _wait_physics(ticks)
        # GELATIN_SHOT_LAYOUT=drag — схватить куб мышью и тянуть в сторону:
        # снимок «желе тянется за курсором» для сайта (без живой мыши).
        if OS.get_environment("GELATIN_SHOT_LAYOUT") == "drag" and not jellies.is_empty():
                var c = jellies[0]
                var sp := camera.unproject_position(c.global_position)
                last_mouse = sp
                _start_drag({"collider": c, "position": c.global_position})
                last_mouse = sp + Vector2(-170.0, -190.0)
                _update_drag_target()
                await _wait_physics(110)
        # Додерживаем меш под финальную позу и снимаем два кадра подряд
        # (первый может быть ещё не перерисован после физики).
        await get_tree().process_frame
        await get_tree().process_frame
        var img := get_viewport().get_texture().get_image()
        img.save_png(path)
        print("[SHOT] saved: ", path, " (", jellies.size(), " cubes)")
        get_tree().quit(0)


# ======================================================================
#  МИР
# ======================================================================

func _build_world() -> void:
        # --- камера ---
        camera = Camera3D.new()
        camera.fov = 55.0
        camera.near = 0.1
        # Дальше ~56 м от камеры в кадре нет геометрии (арена 16×16 + пол),
        # а более тесный depth-диапазон даёт точнее z-буфер. Небо рисуется
        # фоном и дальней плоскостью не режется.
        camera.far = 60.0
        add_child(camera)
        camera.current = true
        _update_camera()

        # --- солнце (мягкий тёплый ключевой свет) ---
        var sun := DirectionalLight3D.new()
        sun.rotation_degrees = Vector3(-48.0, -38.0, 0.0)
        sun.light_color = Color(1.0, 0.93, 0.82)
        sun.light_energy = 1.2
        sun.shadow_enabled = true
        sun.shadow_blur = 0.4
        # Солнце не точечное: мягче блики и нет «искр» на фасках плитки вдали
        sun.light_angular_distance = 1.0
        sun.directional_shadow_max_distance = 45.0
        add_child(sun)

        # --- холодная контровая подсветка для объёма кубов ---
        var rim_light := DirectionalLight3D.new()
        rim_light.rotation_degrees = Vector3(-24.0, 142.0, 0.0)
        rim_light.light_color = Color(0.62, 0.70, 0.82)
        rim_light.light_energy = 0.16
        add_child(rim_light)

        # --- окружение: тёплая студия, приглушённый задник ---
        var env := Environment.new()
        var sky_mat := ProceduralSkyMaterial.new()
        sky_mat.sky_top_color = Color(0.29, 0.27, 0.33)
        sky_mat.sky_horizon_color = Color(0.74, 0.63, 0.52)
        sky_mat.ground_bottom_color = Color(0.16, 0.15, 0.16)
        sky_mat.ground_horizon_color = Color(0.42, 0.37, 0.33)
        sky_mat.sun_angle_max = 20.0
        var sky := Sky.new()
        sky.sky_material = sky_mat
        env.background_mode = Environment.BG_SKY
        env.sky = sky
        env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
        env.ambient_light_color = Color(0.46, 0.43, 0.42)
        env.ambient_light_energy = 0.24
        env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
        env.fog_enabled = true
        env.fog_light_color = Color(0.42, 0.38, 0.35)
        env.fog_density = 0.004
        env.glow_enabled = true
        env.glow_intensity = 0.22
        env.glow_bloom = 0.0
        var we := WorldEnvironment.new()
        we.environment = env
        add_child(we)

        # --- пол: объёмные плитки (TileFloor) на плите-затирке ---
        # Визуально лицевая грань плиток — ровно на y = 0, коллизия — тот же
        # невидимый бокс, что и раньше: физика и спавн по клику не меняются.
        var floor_body := StaticBody3D.new()
        var col := CollisionShape3D.new()
        var box := BoxShape3D.new()
        box.size = Vector3(40.0, 0.4, 40.0)
        col.shape = box
        floor_body.add_child(col)
        floor_body.position = Vector3(0.0, -0.2, 0.0)
        add_child(floor_body)
        add_child(TileFloor.new())

        # --- невидимые борта по периметру + потолок (кубы не улетают) ---
        for i in 4:
                var along_x := i % 2 == 0
                var sgn := -1.0 if i < 2 else 1.0
                var w := StaticBody3D.new()
                var wc := CollisionShape3D.new()
                var wsh := BoxShape3D.new()
                wsh.size = Vector3(ARENA * 2.0 + 0.6, WALL_H, 0.3) if along_x else Vector3(0.3, WALL_H, ARENA * 2.0 + 0.6)
                wc.shape = wsh
                w.add_child(wc)
                w.position = Vector3(0.0, WALL_H * 0.5, sgn * (ARENA + 0.15)) if along_x else Vector3(sgn * (ARENA + 0.15), WALL_H * 0.5, 0.0)
                add_child(w)

        var ceil := StaticBody3D.new()
        var cc2 := CollisionShape3D.new()
        var csh := BoxShape3D.new()
        csh.size = Vector3(40.0, 0.4, 40.0)
        cc2.shape = csh
        ceil.add_child(cc2)
        ceil.position = Vector3(0.0, CEIL_Y, 0.0)
        add_child(ceil)

        _build_materials()


func _build_materials() -> void:
        # Материалы желе — в одном месте (JellyCube.make_material): оболочка с
        # аддитивным светом + нутро с цветным поглощением. Баланс
        # прозрачности/свечения — константы в начале jelly_cube.gd.
        for c in PALETTE:
                _mats.push_back(JellyCube.make_material(c))


func _process(_delta: float) -> void:
        # Порядок отрисовки прозрачных кубов (дальний — раньше, нутро — раньше
        # оболочки): пересчитываем по позиции камеры, дёшево (N расстояний + сортировка).
        if camera != null and not jellies.is_empty():
                JellyCube.sort_render_order(jellies, camera.global_position)


func _update_camera() -> void:
        if camera == null:
                return
        var dir := Vector3(
                cos(cam_pitch) * sin(cam_yaw),
                sin(cam_pitch),
                cos(cam_pitch) * cos(cam_yaw)
        )
        camera.position = cam_target + dir * cam_dist
        camera.look_at(cam_target, Vector3.UP)


# ======================================================================
#  КУБЫ
# ======================================================================

func spawn_cube(at := Vector3.INF, sz := 0.0):
        # Лимита количества кубов нет: сколько наспавнили — столько и живёт.
        # Размер у всех кубов одинаковый — средний (CUBE_SIZE).
        var cube := JellyCube.new()
        add_child(cube)
        var s := sz if sz > 0.0 else CUBE_SIZE
        cube.setup(s, _mats[randi() % _mats.size()], params)
        var p := at
        if p == Vector3.INF:
                p = Vector3(randf_range(-2.5, 2.5), randf_range(3.5, 5.5), randf_range(-2.5, 2.5))
        cube.position = p
        cube.linear_velocity = Vector3(randf_range(-1.0, 1.0), randf_range(-1.0, 0.0), randf_range(-1.0, 1.0))
        cube.angular_velocity = Vector3(randf_range(-2.0, 2.0), randf_range(-2.0, 2.0), randf_range(-2.0, 2.0))
        jellies.push_back(cube)
        _update_info()
        return cube


func clear_all() -> void:
        grabbed = null
        # Кубы в середине «пуфа» конвейера уже вне списка желе, но ещё живы:
        # убираем и их, иначе после очистки останутся замершие крошки.
        if conveyor != null and is_instance_valid(conveyor):
                conveyor.finish_poofs()
        for j in jellies:
                j.queue_free()
        jellies.clear()
        _update_info()


func remove_cube(c) -> void:
        # Убираем один куб из сцены и списка (исчезновение на конвейере).
        var i := jellies.find(c)
        if i >= 0:
                jellies.remove_at(i)
        if grabbed == c:
                grabbed = null
        _update_info()


func spawn_cube_calm(pos: Vector3):
        # «Спокойный» куб для конвейера: без кувырков — падает из трубы
        # ровно, приземляется на ленту плашмя и плюхается уже на ней.
        var c = spawn_cube(pos, CUBE_SIZE)
        if c == null:
                return null
        c.linear_velocity = Vector3(0.0, -1.0, 0.0)
        c.angular_velocity = Vector3.ZERO
        c.rotation = Vector3(0.0, randf_range(-0.10, 0.10), 0.0)
        return c


# ======================================================================
#       РЕЖИМЫ: песочница / конвейер
# ======================================================================

func _apply_cam_preset() -> void:
        # Камера по умолчанию для текущего режима (дальше пользователь
        # свободно вращает/панорамирует — пресет только точка входа).
        if mode == MODE_CONVEYOR:
                # Г-образная линия: смотрим из угла, где видны обе прямые и дуга.
                cam_target = Vector3(-0.3, 0.5, -4.6)
                cam_yaw = -0.36
                cam_pitch = 0.44
                cam_dist = 18.0
        else:
                cam_target = Vector3(0.0, 0.9, 0.0)
                cam_yaw = -0.65
                cam_pitch = 0.38
                cam_dist = 9.5
        _update_camera()


func _enter_conveyor() -> void:
        conveyor = ConveyorBelt.new()
        add_child(conveyor)
        conveyor.setup(self)
        conveyor.preseed()
        _apply_cam_preset()


func _enter_sandbox() -> void:
        _apply_cam_preset()
        spawn_cube(Vector3(-1.2, 3.0, 0.4), CUBE_SIZE)
        spawn_cube(Vector3(1.4, 4.2, -0.8), CUBE_SIZE)
        spawn_cube(Vector3(0.1, 5.2, 1.1), CUBE_SIZE)


func switch_mode() -> void:
        # Переключение песочница ⇄ конвейер: сцена очищается, режим
        # пересобирается с нуля (кубы с ленты в песочницу не переносятся).
        if grabbed != null:
                _end_drag()
        clear_all()
        if conveyor != null and is_instance_valid(conveyor):
                conveyor.queue_free()
                conveyor = null
        mode = MODE_CONVEYOR if mode == MODE_SANDBOX else MODE_SANDBOX
        if mode == MODE_CONVEYOR:
                _enter_conveyor()
        else:
                _enter_sandbox()
        _refresh_mode_ui()


func _refresh_mode_ui() -> void:
        var conveyor_now := mode == MODE_CONVEYOR
        if _title_label != null:
                _title_label.text = "GELATIN LAB · КОНВЕЙЕР" if conveyor_now else "GELATIN LAB"
        if _hint_label != null:
                _hint_label.text = _hint_text()
        if _mode_button != null:
                _mode_button.text = "« Песочница (M)" if conveyor_now else "» Конвейер (M)"


func _hint_text() -> String:
        if mode == MODE_CONVEYOR:
                return "ЛКМ по кубу — схватить и швырять\nкубы сыплются из трубы и едут по конвейеру\nлента ведёт через поворот, за концом кубы исчезают\nЛКМ по пустому месту — вращать камеру\nПКМ — панорама · колесо — зум\nSpace — ещё куб · R — очистить · M — песочница\nEsc — главное меню"
        return "ЛКМ по кубу — схватить и таскать\nЛКМ по полу — бросить туда куб\nЛКМ по пустому месту — вращать камеру\nПКМ — панорама · колесо — зум\nSpace — новый куб (без лимита) · R — очистить\nM — режим «Конвейер» · Esc — главное меню"


func _open_menu() -> void:
        # Esc / кнопка «Меню» — возврат в главное меню. Сцена пересоздаётся
        # с нуля, так что чистить кубов вручную не нужно.
        if grabbed != null:
                _end_drag()
        Game.start_mode = ""
        get_tree().change_scene_to_file("res://scenes/menu.tscn")


# ======================================================================
#  ВВОД: камера, хватание, спавн по клику
# ======================================================================

func _unhandled_input(event: InputEvent) -> void:
        if event is InputEventMouseButton:
                var mb := event as InputEventMouseButton
                match mb.button_index:
                        MOUSE_BUTTON_LEFT:
                                if mb.pressed:
                                        var hit = _pick_jelly(mb.position)
                                        if hit != null:
                                                _start_drag(hit)
                                        else:
                                                orbiting = true
                                                _press_pos = mb.position
                                                _press_time = Time.get_ticks_msec() * 0.001
                                                _press_moved = false
                                else:
                                        orbiting = false
                                        if grabbed != null:
                                                _end_drag()
                                        elif not _press_moved and Time.get_ticks_msec() * 0.001 - _press_time < 0.35:
                                                _try_floor_spawn(mb.position)
                        MOUSE_BUTTON_RIGHT:
                                panning = mb.pressed
                        MOUSE_BUTTON_WHEEL_UP:
                                if mb.pressed:
                                        cam_dist = clampf(cam_dist * 0.9, 3.5, 18.0)
                                        _update_camera()
                        MOUSE_BUTTON_WHEEL_DOWN:
                                if mb.pressed:
                                        cam_dist = clampf(cam_dist * 1.1, 3.5, 18.0)
                                        _update_camera()
        elif event is InputEventMouseMotion:
                var mm := event as InputEventMouseMotion
                last_mouse = mm.position
                if grabbed != null:
                        _update_drag_target()
                elif orbiting:
                        if (mm.position - _press_pos).length() > 6.0:
                                _press_moved = true
                        cam_yaw -= mm.relative.x * 0.005
                        cam_pitch = clampf(cam_pitch + mm.relative.y * 0.005, 0.08, 1.35)
                        _update_camera()
                elif panning:
                        var basis := camera.global_transform.basis
                        cam_target += (-basis.x * mm.relative.x + basis.y * mm.relative.y) * (cam_dist * 0.0016)
                        cam_target.x = clampf(cam_target.x, -ARENA + 2.0, ARENA - 2.0)
                        cam_target.y = clampf(cam_target.y, 0.3, 6.0)
                        cam_target.z = clampf(cam_target.z, -ARENA + 2.0, ARENA - 2.0)
                        _update_camera()
        elif event is InputEventKey:
                var ke := event as InputEventKey
                if ke.pressed and not ke.echo:
                        match ke.keycode:
                                KEY_SPACE:
                                        spawn_cube()
                                KEY_R:
                                        clear_all()
                                KEY_M:
                                        switch_mode()
                                KEY_ESCAPE:
                                        if grabbed != null:
                                                _end_drag()
                                        else:
                                                _open_menu()


func _pick_jelly(mpos: Vector2):
        var from := camera.project_ray_origin(mpos)
        var dir := camera.project_ray_normal(mpos)
        var space := camera.get_world_3d().direct_space_state
        var query := PhysicsRayQueryParameters3D.create(from, from + dir * 60.0)
        var hit := space.intersect_ray(query)
        if hit.is_empty():
                return null
        var collider = hit.collider
        if collider != null and collider.has_method("start_grab"):
                return hit
        return null


func _start_drag(hit: Dictionary) -> void:
        grabbed = hit.collider
        grab_plane = Plane(-camera.global_transform.basis.z, hit.position)
        grabbed.start_grab(grabbed.to_local(hit.position))
        _update_drag_target()
        # Будим соседей у захвата: спящее желе под кубом не тикает и не
        # узнаёт, что нагрузка ушла — просадка осталась бы замороженной.
        # can_sleep=false на один аудит: без активности Godot усыпляет тело
        # обратно мгновенно; куб сам вернёт can_sleep, когда просадка сойдётся.
        for j in jellies:
                if j != grabbed and j.sleeping \
                                and j.global_position.distance_squared_to(hit.position) < 20.0:
                        j.can_sleep = false
                        j.sleeping = false


func _update_drag_target() -> void:
        if grabbed == null:
                return
        var from := camera.project_ray_origin(last_mouse)
        var dir := camera.project_ray_normal(last_mouse)
        var t = grab_plane.intersects_ray(from, dir)
        if t != null:
                var p: Vector3 = t
                p.x = clampf(p.x, -ARENA + 0.4, ARENA - 0.4)
                p.y = clampf(p.y, 0.35, 10.0)
                p.z = clampf(p.z, -ARENA + 0.4, ARENA - 0.4)
                grabbed.set_drag_target(p)


func _end_drag() -> void:
        if grabbed != null:
                grabbed.end_grab()
                grabbed = null


func _try_floor_spawn(mpos: Vector2) -> void:
        var from := camera.project_ray_origin(mpos)
        var dir := camera.project_ray_normal(mpos)
        var t = Plane(Vector3.UP, 0.0).intersects_ray(from, dir)
        if t == null:
                return
        var p: Vector3 = t
        if absf(p.x) <= ARENA - 0.8 and absf(p.z) <= ARENA - 0.8:
                spawn_cube(Vector3(p.x, 4.2, p.z))


# ======================================================================
#  UI
# ======================================================================

func _build_ui() -> void:
        # GELATIN_HIDE_UI=1 — служебный режим для чистых скриншотов без интерфейса.
        if OS.get_environment("GELATIN_HIDE_UI") != "":
                return
        var layer := CanvasLayer.new()
        add_child(layer)

        # --- подсказки слева сверху ---
        var info := PanelContainer.new()
        info.set_anchors_and_offsets_preset(Control.PRESET_TOP_LEFT, Control.PRESET_MODE_MINSIZE, 14)
        _style_panel(info)
        layer.add_child(info)
        var ivb := VBoxContainer.new()
        ivb.add_theme_constant_override("separation", 4)
        info.add_child(ivb)
        var title := Label.new()
        title.text = "GELATIN LAB"
        title.add_theme_font_size_override("font_size", 22)
        title.add_theme_color_override("font_color", Color(0.32, 0.13, 0.18))
        ivb.add_child(title)
        _title_label = title
        var hint := Label.new()
        hint.text = "ЛКМ по кубу — схватить и таскать\nЛКМ по полу — бросить туда куб\nЛКМ по пустому месту — вращать камеру\nПКМ — панорама · колесо — зум\nSpace — новый куб (без лимита) · R — очистить"
        hint.add_theme_font_size_override("font_size", 12)
        hint.add_theme_color_override("font_color", Color(0.45, 0.35, 0.37))
        ivb.add_child(hint)
        _hint_label = hint

        # --- счётчик и FPS справа сверху ---
        # grow BEGIN: текст растёт ВЛЕВО от правого края, а не за экран.
        _info_label = Label.new()
        _info_label.set_anchors_and_offsets_preset(Control.PRESET_TOP_RIGHT, Control.PRESET_MODE_MINSIZE, 14)
        _info_label.grow_horizontal = Control.GROW_DIRECTION_BEGIN
        _info_label.grow_vertical = Control.GROW_DIRECTION_END
        _info_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
        _info_label.add_theme_font_size_override("font_size", 12)
        _info_label.add_theme_color_override("font_color", Color(0.45, 0.35, 0.37))
        layer.add_child(_info_label)

        # --- панель управления снизу ---
        # ВАЖНО: панель строится, когда её содержимое уже добавлено, а якорь
        # «низ-центр» + grow BOTH/BEGIN не даёт ей уехать за край экрана
        # (раньше панель росла вниз от якоря и кнопки оказывались за кадром).
        var bar := PanelContainer.new()
        _style_panel(bar)
        layer.add_child(bar)
        var hb := HBoxContainer.new()
        hb.add_theme_constant_override("separation", 18)
        bar.add_child(hb)

        var b_spawn := Button.new()
        b_spawn.text = "＋ Куб (Space)"
        b_spawn.pressed.connect(spawn_cube)
        hb.add_child(b_spawn)
        var b_clear := Button.new()
        b_clear.text = "Очистить (R)"
        b_clear.pressed.connect(clear_all)
        hb.add_child(b_clear)
        var b_mode := Button.new()
        b_mode.text = "» Конвейер (M)"
        b_mode.pressed.connect(switch_mode)
        hb.add_child(b_mode)
        _mode_button = b_mode
        var b_menu := Button.new()
        b_menu.text = "≡ Меню (Esc)"
        b_menu.pressed.connect(_open_menu)
        hb.add_child(b_menu)

        # Настроек-ползунков больше нет: желе настроено сразу — сочная
        # деформация и спокойное реалистичное затухание без лишних ручек.

        # якорим ПОСЛЕ наполнения: минимальный размер уже известен, панель
        # встаёт по центру низа целиком внутри экрана
        bar.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM, Control.PRESET_MODE_MINSIZE, 14)
        bar.grow_horizontal = Control.GROW_DIRECTION_BOTH
        bar.grow_vertical = Control.GROW_DIRECTION_BEGIN

        var timer := Timer.new()
        timer.wait_time = 0.3
        timer.autostart = true
        timer.timeout.connect(_update_info)
        add_child(timer)
        _update_info()
        _refresh_mode_ui()


func _style_panel(p: PanelContainer) -> void:
        var sb := StyleBoxFlat.new()
        sb.bg_color = Color(1.0, 0.985, 0.97, 0.88)
        sb.corner_radius_top_left = 14
        sb.corner_radius_top_right = 14
        sb.corner_radius_bottom_left = 14
        sb.corner_radius_bottom_right = 14
        sb.content_margin_left = 14.0
        sb.content_margin_right = 14.0
        sb.content_margin_top = 10.0
        sb.content_margin_bottom = 10.0
        sb.border_width_bottom = 1
        sb.border_width_top = 1
        sb.border_width_left = 1
        sb.border_width_right = 1
        sb.border_color = Color(0.0, 0.0, 0.0, 0.06)
        p.add_theme_stylebox_override("panel", sb)


func _update_info() -> void:
        if _info_label != null:
                _info_label.text = "Кубов: %d\nFPS: %d" % [jellies.size(), Engine.get_frames_per_second()]


# ======================================================================
#  САМОПРОВЕРКА (headless): стабильность, границы, NaN-контроль
# ======================================================================

func _wait_physics(frames: int) -> void:
        for i in frames:
                await get_tree().physics_frame


func _run_self_test() -> void:
        seed(777)  # детерминированные броски/цвета: A/B-сравнение путей точно
        await get_tree().physics_frame
        print("[TEST] self-test started")
        clear_all()
        for i in 5:
                spawn_cube(Vector3(i * 1.1 - 2.2, 2.5 + i * 0.8, (i % 2) * 1.0 - 0.5), CUBE_SIZE)
        await _wait_physics(200)
        var ok := true
        var report := ""
        for j in jellies:
                var p: Vector3 = j.global_position
                if is_nan(p.x) or is_nan(p.y) or is_nan(p.z) or is_inf(p.x) or is_inf(p.y) or is_inf(p.z):
                        ok = false
                        report += " NaN-pos;"
                elif p.y < 0.0 or p.y > 15.0:
                        ok = false
                        report += " y=%.2f;" % p.y
                if not j.offsets_ok():
                        ok = false
                        report += " bad-offsets;"
                var mo: float = j.max_offset_ratio()
                if mo > 0.45:
                        ok = false
                        report += " off-ratio=%.2f;" % mo
        print("[TEST] after settle y: ", jellies.map(func(j): return "%.2f" % j.global_position.y))
        print("[TEST] after settle wobble: ", jellies.map(func(j): return "%.3f" % j.max_offset_ratio()))
        # --- кубы не проваливаются сквозь пол визуально ---
        # (после успокоения ни одна вершина рендер-меша не ниже порога)
        # Замер делаем ПОСЛЕ кадра процесса: физтик двигает тело уже после
        # последней сборки меша, а пересборка под новую позу происходит в
        # _process этого же кадра — как и в реальном рендере.
        await get_tree().process_frame
        var min_mesh_y := 999.0
        for j in jellies:
                var marr: Array = j.arr_mesh.surface_get_arrays(0)
                var mvs: PackedVector3Array = marr[Mesh.ARRAY_VERTEX]
                for vv in mvs:
                        min_mesh_y = minf(min_mesh_y, (j.to_global(vv)).y)
        print("[TEST] min mesh height above floor: %.4f" % min_mesh_y)
        # Допуск до -2 мм: редкая поза покоя может оставить кламп-лаг порядка
        # миллиметра до финальной пересборки (суб-пиксельно, на вид не влияет).
        # Реальные регрессии (вершины на сантиметры под полом) всё равно ловятся.
        if min_mesh_y < -0.002:
                ok = false
                report += " mesh-below-floor(%.4f);" % min_mesh_y
        # --- проверка геометрии меша ---
        var probe = jellies[0]
        var mesh: ArrayMesh = probe.arr_mesh
        var arrays: Array = mesh.surface_get_arrays(0)
        var mverts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
        var mnorms: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
        var mindex: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
        var outward := 0
        for i in mverts.size():
                if mnorms[i].dot(mverts[i]) > 0.0:
                        outward += 1
        print("[TEST] mesh: verts=%d tris=%d outward-normals=%d/%d" % [mverts.size(), mindex.size() / 3, outward, mverts.size()])
        if mesh.get_surface_count() != 1 or mverts.size() != probe.rv_count or mindex.size() != probe.tri_idx.size():
                ok = false
                report += " mesh-topology;"
        if outward < mverts.size() * 0.9:
                ok = false
                report += " normals-inward;"
        # --- форма покоя: плоские грани в центре + скруглённые рёбра/углы ---
        # Свежий куб создаётся с нулевыми смещениями — нормали чисто
        # аналитические: 6×9 = 54 вершины в центрах граней строго осевые
        # (плоские грани), остальные 96 — диагональные нормали фасок
        # (рёбра ~45°, углы ~55° от оси).
        var fresh = spawn_cube(Vector3(0.0, 7.0, 0.0), 1.0)
        var farr: Array = fresh.arr_mesh.surface_get_arrays(0)
        var fnorms: PackedVector3Array = farr[Mesh.ARRAY_NORMAL]
        var axis_aligned := 0
        var fillet := 0
        for i in fnorms.size():
                var nn: Vector3 = fnorms[i]
                var mx := maxf(absf(nn.x), maxf(absf(nn.y), absf(nn.z)))
                if mx > 0.9999:
                        axis_aligned += 1
                elif mx > 0.5:
                        fillet += 1
        print("[TEST] rest normals: flat=%d fillet=%d total=%d" % [axis_aligned, fillet, fnorms.size()])
        if axis_aligned != 54 or fillet != fnorms.size() - 54:
                ok = false
                report += " rest-shape(flat=%d,fillet=%d);" % [axis_aligned, fillet]
        # --- физика тоже скруглена: в форме столкновений нет острых углов ---
        var sharp_corners := 0
        var flat_pts := 0
        var hull_pts := -1
        for ch in fresh.get_children():
                if ch is CollisionShape3D and ch.shape is ConvexPolygonShape3D:
                        var pts: PackedVector3Array = ch.shape.points
                        hull_pts = pts.size()
                        for pnt in pts:
                                var ax := Vector3(absf(pnt.x), absf(pnt.y), absf(pnt.z))
                                if minf(ax.x, minf(ax.y, ax.z)) > 0.46:
                                        sharp_corners += 1
                                if maxf(ax.x, maxf(ax.y, ax.z)) > 0.499:
                                        flat_pts += 1
                        break
        print("[TEST] collision hull: points=%d flat-face-pts=%d sharp-corners=%d" % [hull_pts, flat_pts, sharp_corners])
        if sharp_corners != 0 or flat_pts < 6 or hull_pts < 0:
                ok = false
                report += " hull-not-rounded;"
        # --- бросок с трекингом пика деформации ---
        var t0 = jellies[0]
        t0.linear_velocity = Vector3(14.0, 9.0, 3.0)
        t0.angular_velocity = Vector3(8.0, 2.0, 5.0)
        var peak := 0.0
        for i in 90:
                await _wait_physics(1)
                for j in jellies:
                        peak = maxf(peak, j.max_offset_ratio())
        print("[TEST] peak wobble during throw: %.3f" % peak)
        if peak < 0.10 or peak > 0.43:
                ok = false
                report += " throw-peak=%.3f;" % peak
        await _wait_physics(90)
        for j in jellies:
                var p: Vector3 = j.global_position
                if absf(p.x) > ARENA + 1.5 or absf(p.z) > ARENA + 1.5 or p.y > CEIL_Y + 1.5 or p.y < -0.5:
                        ok = false
                        report += " escaped(%.1f,%.1f,%.1f);" % [p.x, p.y, p.z]
                if not j.offsets_ok():
                        ok = false
                        report += " bad-offsets-throw;"
        print("[TEST] after throw wobble: ", jellies.map(func(j): return "%.3f" % j.max_offset_ratio()))
        # --- скорость успокоения: за какое время дрожь гаснет ниже 2% ---
        # Ключевая метрика «меньше дрожат»: после броска все кубы должны
        # успокоиться за заметно меньшее время, чем висела дрожь раньше.
        var decay_ticks := 0
        var all_calm := false
        for i in 300:
                var mx := 0.0
                for j in jellies:
                        mx = maxf(mx, j.max_offset_ratio())
                if mx < 0.02:
                        all_calm = true
                        break
                decay_ticks += 1
                await _wait_physics(1)
        var decay_s := decay_ticks / 60.0
        print("[TEST] wobble decay to <2%%: %.2f s" % decay_s)
        if not all_calm or decay_s > 2.2:
                ok = false
                report += " jitter-too-long(%.2fs);" % decay_s
        # --- перетаскивание ---
        var g = jellies[1]
        g.start_grab(Vector3(0.25, 0.25, 0.25))
        var drag_peak := 0.0
        for k in 60:
                g.set_drag_target(Vector3(sin(k * 0.25) * 2.0, 1.6, cos(k * 0.25) * 2.0))
                await _wait_physics(2)
                drag_peak = maxf(drag_peak, g.max_offset_ratio())
        g.end_grab()
        print("[TEST] peak wobble during drag: %.3f" % drag_peak)
        if drag_peak < 0.05 or drag_peak > 0.43:
                ok = false
                report += " drag-peak=%.3f;" % drag_peak
        await _wait_physics(150)
        for j in jellies:
                if not j.offsets_ok():
                        ok = false
                        report += " bad-offsets-drag;"
                var mo: float = j.max_offset_ratio()
                if mo > 0.45:
                        ok = false
                        report += " drag-off-ratio=%.2f;" % mo
        print("[TEST] after drag wobble: ", jellies.map(func(j): return "%.3f" % j.max_offset_ratio()))
        # --- статическая просадка: покой, стопка, снятие нагрузки ---
        # Желе под собственным весом оседает, под стопкой — сильнее,
        # а когда нагрузку снимают — мягко отпружинивает возвратной волной.
        clear_all()
        var bot = spawn_cube(Vector3(0.0, 1.05, 0.0), CUBE_SIZE)
        bot.linear_velocity = Vector3.ZERO
        bot.angular_velocity = Vector3.ZERO
        var topc = spawn_cube(Vector3(0.0, 2.30, 0.0), CUBE_SIZE)
        topc.linear_velocity = Vector3.ZERO
        topc.angular_velocity = Vector3.ZERO
        await _wait_physics(240)
        var sag_bot: float = bot.sag_ratio()
        var sag_top: float = topc.sag_ratio()
        print("[TEST] rest sag: bottom=%.3f top=%.3f" % [sag_bot, sag_top])
        if sag_bot < 0.02 or sag_bot > 0.115 or sag_top < 0.015 or sag_top > 0.085:
                ok = false
                report += " sag-missing(bot=%.3f,top=%.3f);" % [sag_bot, sag_top]
        if sag_bot <= sag_top:
                ok = false
                report += " sag-stack(bot=%.3f,top=%.3f);" % [sag_bot, sag_top]
        # стопка реально ниже идеальных двух размеров (куб к кубу, без щели):
        # меряем ВИЗУАЛЬНЫЙ верхний слой меша, а не физическое тело
        await get_tree().process_frame
        var tarr: Array = topc.arr_mesh.surface_get_arrays(0)
        var tvs: PackedVector3Array = tarr[Mesh.ARRAY_VERTEX]
        var stack_h := -999.0
        for vv in tvs:
                stack_h = maxf(stack_h, (topc.to_global(vv)).y)
        print("[TEST] stack height: %.3f (идеал 2.0)" % stack_h)
        if stack_h > 1.97 or stack_h < 1.2:
                ok = false
                report += " sag-height(%.3f);" % stack_h
        # верхний куб исчез — нижний качнётся возвратной волной
        topc.queue_free()
        jellies.erase(topc)
        bot.can_sleep = false
        bot.sleeping = false
        var rebound := 0.0
        for i in 70:
                await _wait_physics(1)
                rebound = maxf(rebound, bot.max_offset_ratio())
        print("[TEST] unload rebound peak: %.3f" % rebound)
        if rebound < 0.006:
                ok = false
                report += " no-rebound(%.3f);" % rebound
        # --- плюх: падение с 4 м обязательно даёт видимую деформацию ---
        # (главный сценарий: приземление на пол должно плюхаться всегда)
        clear_all()
        var dropper = spawn_cube(Vector3(0.0, 4.5, 0.0), CUBE_SIZE)
        dropper.linear_velocity = Vector3.ZERO
        dropper.angular_velocity = Vector3.ZERO
        var drop_peak := 0.0
        for i in 130:
                await _wait_physics(1)
                drop_peak = maxf(drop_peak, dropper.max_offset_ratio())
        print("[TEST] drop-from-4m squash peak: %.3f" % drop_peak)
        if drop_peak < 0.08:
                ok = false
                report += " drop-peak=%.3f;" % drop_peak
        # --- нагрузочный тест: десятки кубов одновременно (лимита в игре нет) ---
        clear_all()
        JellyCube.profile_on = true
        JellyCube.prof_integrate_us = 0
        JellyCube.prof_mesh_us = 0
        JellyCube.prof_blob_us = 0
        for i in STRESS_CUBES:
                spawn_cube(Vector3(randf_range(-3.0, 3.0), randf_range(4.0, 10.0), randf_range(-3.0, 3.0)))
        var t_start := Time.get_ticks_msec()
        await _wait_physics(150)
        var t_mid := Time.get_ticks_msec()
        var lat_rain := JellyCube.prof_integrate_us
        var mesh_rain := JellyCube.prof_mesh_us
        await _wait_physics(150)
        var ms := Time.get_ticks_msec() - t_start
        print("[TEST] stress %d cubes / 300 ticks: %d ms (%.2f ms per tick)" % [STRESS_CUBES, ms, ms / 300.0])
        print("[TEST] stress phases: rain %d ms / settle %d ms" % [t_mid - t_start, Time.get_ticks_msec() - t_mid])
        print("[TEST] script total: lattice %d ms / mesh %d ms / blob %d ms" % [
                JellyCube.prof_integrate_us / 1000, JellyCube.prof_mesh_us / 1000, JellyCube.prof_blob_us / 1000])
        print("[TEST] mesh split: vfill %d ms / normals %d ms / cpp-surface %d ms" % [
                JellyCube.prof_vfill_us / 1000, JellyCube.prof_nnorm_us / 1000, JellyCube.prof_cpp_us / 1000])
        print("[TEST] lattice split: springs %d ms / edges %d ms / integrate %d ms" % [
                JellyCube.prof_loop1_us / 1000, JellyCube.prof_loop2_us / 1000, JellyCube.prof_loop3_us / 1000])
        print("[TEST] script rain: lattice %d ms / mesh %d ms; settle: lattice %d ms / mesh %d ms" % [
                lat_rain / 1000, mesh_rain / 1000,
                (JellyCube.prof_integrate_us - lat_rain) / 1000, (JellyCube.prof_mesh_us - mesh_rain) / 1000])
        JellyCube.profile_on = false
        for j in jellies:
                if not j.offsets_ok():
                        ok = false
                        report += " bad-offsets-stress;"
        print("[TEST] RESULT=", "PASS" if ok else "FAIL", " ", report)
        await get_tree().process_frame
        get_tree().quit(0 if ok else 1)


# ======================================================================
#  САМОПРОВЕРКА КОНВЕЙЕРА (headless): труба → лента → конец → исчезновение
# ======================================================================

func _run_conveyor_test() -> void:
        seed(777)
        print("[TEST] conveyor self-test started")
        await get_tree().physics_frame
        var ok := true
        var report := ""
        if conveyor == null or not is_instance_valid(conveyor):
                print("[TEST] RESULT= FAIL conveyor-not-built")
                get_tree().quit(1)
                return
        # Ускоряем спавнер: тест не должен ждать по 2 с на куб.
        conveyor.spawn_timer.wait_time = 0.7
        conveyor.spawn_timer.start()
        # Константы режима снимаем сразу: дальше в тесте конвейер пересоздаётся.
        var belt_top: float = conveyor.BELT_TOP
        var x_min: float = conveyor.START_X - 8.0
        var z_min: float = conveyor.Z_END2 - 8.0
        # --- лента везёт куб ---
        var rider = spawn_cube_calm(Vector3(conveyor.START_X + 2.0, belt_top + 0.55, 0.0))
        var x0: float = rider.global_position.x
        await _wait_physics(120)
        var dx: float = rider.global_position.x - x0
        print("[TEST] belt drag over 2 s: dx=%.2f m" % dx)
        if dx < 0.6:
                ok = false
                report += " belt-drag(%.2f);" % dx
        # --- куб проходит дугу и выезжает на вторую прямую ---
        var t0 := Time.get_ticks_msec()
        while is_instance_valid(rider) and rider.global_position.z > conveyor.Z2 - 0.8 \
                        and Time.get_ticks_msec() - t0 < 15000:
                await _wait_physics(2)
        if is_instance_valid(rider):
                print("[TEST] rider reached 2nd leg after %d ms (z=%.1f)" % [Time.get_ticks_msec() - t0, rider.global_position.z])
                if rider.global_position.z > conveyor.Z2 - 0.8:
                        ok = false
                        report += " arc-stall;"
        else:
                print("[TEST] rider despawned before arc check (passed whole line)")
        # --- куб доезжает до конца и исчезает ---
        t0 = Time.get_ticks_msec()
        while conveyor.despawned_count < 1 and Time.get_ticks_msec() - t0 < 30000:
                await _wait_physics(2)
        print("[TEST] first despawn after %d ms (total %d)" % [Time.get_ticks_msec() - t0, conveyor.despawned_count])
        if conveyor.despawned_count < 1:
                ok = false
                report += " no-despawn;"
        # --- швыряние: брошенный куб улетает за конец второй ленты и исчезает ---
        var thrown = spawn_cube_calm(Vector3(conveyor.X2, belt_top + 0.55, conveyor.Z2 - 4.0))
        thrown.linear_velocity = Vector3(0.0, 4.0, -13.0)
        thrown.angular_velocity = Vector3(1.0, 3.0, -2.0)
        t0 = Time.get_ticks_msec()
        while is_instance_valid(thrown) and Time.get_ticks_msec() - t0 < 12000:
                await _wait_physics(2)
        print("[TEST] thrown cube despawned: %s" % (not is_instance_valid(thrown)))
        if is_instance_valid(thrown):
                ok = false
                report += " thrown-not-despawned;"
        # --- хватание на ходу: куб с ленты можно снять и потаскать ---
        if jellies.is_empty():
                await _wait_physics(60)
        if not jellies.is_empty():
                var g = jellies[0]
                g.start_grab(Vector3(0.2, 0.2, 0.2))
                for k in 50:
                        g.set_drag_target(Vector3(sin(k * 0.3) * 2.5, belt_top + 1.6, cos(k * 0.3) * 2.5))
                        await _wait_physics(2)
                g.end_grab()
                await _wait_physics(60)
        # --- переключение режимов туда-обратно ---
        switch_mode()
        if mode != MODE_SANDBOX or conveyor != null:
                ok = false
                report += " switch-to-sandbox;"
        if jellies.size() != 3:
                ok = false
                report += " sandbox-cubes(%d);" % jellies.size()
        switch_mode()
        if mode != MODE_CONVEYOR or conveyor == null or not is_instance_valid(conveyor):
                ok = false
                report += " switch-to-conveyor;"
        else:
                # конвейер пересобрался: кубы снова сыплются и исчезают
                t0 = Time.get_ticks_msec()
                while conveyor.despawned_count < 1 and Time.get_ticks_msec() - t0 < 30000:
                        await _wait_physics(2)
                print("[TEST] despawn after re-switch: %d" % conveyor.despawned_count)
                if conveyor.despawned_count < 1:
                        ok = false
                        report += " no-despawn-after-switch;"
        # --- регрессия v1.13: куб, выпавший из трубы, обязан уехать из-под
        #     устья. Раньше устье висело в 1.0 м над лентой (ровно куб) и
        #     нижний срез кольца коллизии клинил кубы о стенку трубы. ---
        if conveyor != null and is_instance_valid(conveyor):
                conveyor.spawn_timer.wait_time = 0.7
                conveyor.spawn_timer.start()
                var under_pipe = null
                t0 = Time.get_ticks_msec()
                while under_pipe == null and Time.get_ticks_msec() - t0 < 10000:
                        await _wait_physics(2)
                        for j in jellies:
                                var pj: Vector3 = j.global_position
                                if absf(pj.x - conveyor.PIPE_X) < 0.8 and absf(pj.z) < 0.8 \
                                                and pj.y > 1.5 and pj.y < conveyor.PIPE_Y0 - 0.3:
                                        under_pipe = j
                                        break
                if under_pipe == null:
                        print("[TEST] no cube seen under pipe mouth")
                elif is_instance_valid(under_pipe):
                        t0 = Time.get_ticks_msec()
                        while is_instance_valid(under_pipe) \
                                        and under_pipe.global_position.x < conveyor.PIPE_X + 2.2 \
                                        and Time.get_ticks_msec() - t0 < 8000:
                                await _wait_physics(2)
                        if is_instance_valid(under_pipe) \
                                        and under_pipe.global_position.x < conveyor.PIPE_X + 2.2:
                                ok = false
                                report += " pipe-clog(%.2f,%.2f);" % [under_pipe.global_position.x, under_pipe.global_position.y]
                        else:
                                print("[TEST] cube cleared the pipe zone OK")
        # --- общий санитарный проход по живым кубам ---
        for j in jellies:
                var p: Vector3 = j.global_position
                if is_nan(p.x) or is_nan(p.y) or is_nan(p.z) or is_inf(p.x) or is_inf(p.y) or is_inf(p.z):
                        ok = false
                        report += " NaN-pos;"
                        continue
                if p.y < -1.0 or p.y > 13.0 or p.x < x_min or p.x > 12.0 \
                                or p.z < z_min or p.z > 12.0:
                        ok = false
                        report += " escaped(%.1f,%.1f,%.1f);" % [p.x, p.y, p.z]
                if not j.offsets_ok():
                        ok = false
                        report += " bad-offsets;"
        print("[TEST] alive cubes at end: %d, despawned total: %d" % [jellies.size(), conveyor.despawned_count])
        print("[TEST] RESULT=", "PASS" if ok else "FAIL", " ", report)
        await get_tree().process_frame
        get_tree().quit(0 if ok else 1)
