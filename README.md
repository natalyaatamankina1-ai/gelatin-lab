# Gelatin Lab

Гиперказуальная 3D-игра про физику желе на **Godot 4.4.1** + промо-сайт на **Next.js 16**.

Версия игры: **v1.14.0**

## О проекте

**Gelatin Lab** — физическая аркада про желейные кубики: растягивай, бросай, укладывай в формы и катай через конвейеры. Особенности:

- Мягкая физика на верлет-системах, вынесенная в C++ GDExtension (`jelly_math`);
- Кастомные шейдеры объёмной прозрачности желе: цветное поглощение по толщине (`blend_mul`) + светящаяся оболочка (`blend_add`) с явным порядком слоёв — куб корректно виден сквозь куб;
- Пол из объёмных 3D-плиток в гингем-палитре (MultiMesh, один draw call на 1600 плиток), модели генерируются Blender-скриптами из `tools/`;
- Промо-сайт с описанием, галереей и загрузкой сборки для Windows.

## Структура репозитория

```
godot/gelatin-lab/     — полный исходный проект игры (Godot 4.4.1)
  ├── scripts/         — геймплей (GDScript): кубы, конвейеры, плиточный пол, меню
  ├── shaders/         — кастомные шейдеры прозрачности желе
  ├── scenes/          — сцены (main.tscn, menu.tscn)
  ├── src/             — исходники C++ GDExtension «jelly_math»
  ├── tools/           — Python-скрипты для Blender: генерация tile.glb / pipe.glb
  ├── bin/             * скомпилированные бинарники GDExtension (не в git)
  └── models/          * GLB-модели (не в git; их *.import включены)
src/                   — промо-сайт (Next.js 16 App Router, Tailwind 4, shadcn/ui)
public/downloads/      * собранные билды игры (не в git)
public/images/         * скриншоты сайта (не в git)
prisma/                — схема БД (SQLite) для сайта
examples/websocket/    — референс realtime-демо (socket.io)
```

`*` — бинарные артефакты, см. раздел «Бинарные артефакты».

## Запуск игры

1. Установите Godot 4.4.1 или новее.
2. Откройте `godot/gelatin-lab/project.godot`.
3. GDExtension собирается из исходников `godot/gelatin-lab/src/` (SCons + godot-cpp, детали в `godot/gelatin-lab/README.md`), либо положите готовые бинарники в `godot/gelatin-lab/bin/`.
4. Запуск сцены — F5. Сборка под Windows: редактор → Project → Export (пресеты в `export_presets.cfg`).

## Запуск сайта

```bash
bun install
bun run db:push
bun run dev
```

## Бинарные артефакты

Git-репозиторий содержит весь исходный код проекта. Крупные бинарные файлы прикладываются отдельно (GitHub Releases или ручная загрузка):

| Путь | Что это | Как получить |
|---|---|---|
| `public/downloads/GelatinLab-Windows-x64.zip` | сборка игры для Windows (v1.14.0) | Releases |
| `godot/gelatin-lab/bin/*` | libjelly_math (.so / .dll) | собрать из `godot/gelatin-lab/src/` |
| `godot/gelatin-lab/models/*.glb` | модели плитки и трубы | `godot/gelatin-lab/tools/*_model.py` (Blender 4.2) |
| `public/images/*` | скриншоты промо-сайта | снимаются из запущенной игры |
| `db/custom.db` | dev-база SQLite | `bun run db:push` |

## Сборка GDExtension (jelly_math)

```bash
cd godot/gelatin-lab
git clone https://github.com/godotengine/godot-cpp --branch 4.4 --recursive
scons platform=windows target=template_release   # и/или platform=linux
```

Готовые `.dll`/`.so` кладутся в `godot/gelatin-lab/bin/` (пути прописаны в `jelly_math.gdextension`).
