# Обновление действующего Sozvon без перенастройки сервера

Для агента с доступом к серверу. Готовь обновление во время работы сервиса, переключай между звонками. В штатном [едином образе](https://github.com/ufna/sozvon/blob/70ad745fe8fb0780c3522b68376e90c8c510f3a3/Dockerfile) клиент лежит в `/app/public`, ключи и сертификаты в `/data`. [Dockerfile.update](Dockerfile.update) собирает только веб-клиент. Финальный слой добавляется к точному образу запущенного контейнера. API, LiveKit, Caddy, точка входа и healthcheck наследуются. **Пересоздание единого контейнера прервёт текущие звонки.**

## 1. Проверь тип установки

Примеры рассчитаны на Bash, Docker Compose v2 и штатный сервис `sozvon` на Linux x86-64. Начни с `docker compose ls` и `docker ps`. Уточни имя проекта, рабочий каталог, все файлы Compose в исходном порядке, профили, переменные и Docker context. Восстанови фактическую команду развёртывания. Не подставляй проект из инструкции для новой установки.

- Для отдельного nginx-клиента обнови только его штатной сборкой с прежними адресами API, WebSocket и ICE. Оставь API и SFU работающими. Путь этого клиента — `/usr/share/nginx/html`.
- Для `docker run` используй исходный скрипт запуска, сохрани старый контейнер остановленным под резервным именем. Повтори все параметры запуска, меняя лишь образ. При откате останови новый контейнер и верни имя старому. Не запускай оба одновременно с одним томом. Если скрипта или проверенной конфигурации нет, ограничься подготовкой образа.
- Для Portainer, Swarm или другого оркестратора обновляй образ в его источнике конфигурации. Не создавай параллельный Compose-проект.
- Если клиент раздаётся из смонтированного каталога или кастомной сборки, проверь источник файлов. Монтирование скроет слой образа. Сначала подготовь обновление этой сборки.

## 2. Зафиксируй исходное состояние

Пример ниже адаптируй под исходную команду и пути. Выполняй блоки в одной Bash-сессии из рабочего каталога развёртывания. `DRAW` — абсолютный путь к скачанному репозиторию патча. Используй новый закрытый каталог для каждой версии. Не публикуй вывод полного inspect, env или config. Не включай трассировку команд с секретами.

```bash
set -euo pipefail
umask 077
DRAW=/opt/Sozvon.Draw
DC=(docker compose -p ИМЯ_ПРОЕКТА --env-file .env -f compose.yaml)
svc=sozvon
cid=$("${DC[@]}" ps -q "$svc")
[[ -n "$cid" && "$cid" != *$'\n'* ]]
old=$(docker inspect -f '{{.Image}}' "$cid")
rev=$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$old")
docker inspect -f '{{range .Mounts}}{{println .Destination .Type .Source}}{{end}}' "$cid"
printf 'Image %s, revision %s\n' "$old" "$rev"
release=$(mktemp -d "$HOME/sozvon-draw-1.1.0.XXXXXXXX")
printf 'Keep release directory %s\n' "$release"
```

Базовая ревизия — `70ad745fe8fb0780c3522b68376e90c8c510f3a3`. Если метки нет, подтверди ревизию по digest и исходным данным деплоя. Если версия другая или её нельзя доказать, остановись до замены. Подготовь перенос на фактическую ревизию отдельно. Не подменяй её версией из патча. Убедись, что в образе стандартные пути и маршрутизация `/api/`, а текущий контейнер healthy. Проверь, что каталог `/data` действительно постоянный. Сохрани защищённую резервную копию тома и конфигурации штатным механизмом. При ручных правках внутри контейнера или отличиях текущего запуска от файлов Compose сначала разберись с ними.

## 3. Собери, пока старый сервис работает

Используй Git и Node.js 24 для установщика, Docker с локальным builder для образа. Имена тегов должны быть свободны. Не подтягивай новый образ Sozvon по latest. Эти команды не обращаются к рабочему тому.

```bash
id=$(basename "$release" | tr '[:upper:]' '[:lower:]')
backup="sozvon-local:before-$id"
next="sozvon-local:draw-$id"
docker image tag "$old" "$backup"
node "$DRAW/install.mjs" install "$release/src"
docker build --pull=false -f "$DRAW/Dockerfile.update" --build-arg "SOZVON_BASE=$backup" \
  -t "$next" "$release/src/apps/client"
docker image inspect -f '{{index .Config.Labels "io.github.hutler.sozvon-draw.version"}}' "$next"
printf 'services:\n  %s:\n    image: %s\n' "$svc" "$backup" > "$release/rollback.yaml"
printf 'services:\n  %s:\n    image: %s\n' "$svc" "$next" > "$release/draw.yaml"
```

Проверь метку `1.1.0`, результат сборки и использование локальной базы. В отличие от полной сборки, старые файлы с хешами остаются доступны ранее открытым вкладкам. Не рассчитывай на автоматическое обновление уже загруженного JavaScript.

## 4. Сравни и переключи

Сравни конфигурацию исходного проекта с реально работающим контейнером, особенно источник тома `/data`, переменные, сети, порты и правила прокси. Далее проверь объединение Compose. Сравнение по хешам исключает только поле образа обновляемого сервиса и не записывает секреты на диск.

```bash
fingerprint() {
  "${DC[@]}" "$@" config --format json | node -e '
    const c = JSON.parse(require("fs").readFileSync(0, "utf8"))
    delete c.services[process.argv[1]].image
    console.log(require("crypto").createHash("sha256").update(JSON.stringify(c)).digest("hex"))
  ' "$svc"
}
original=$(fingerprint)
candidate=$(fingerprint -f "$release/draw.yaml")
previous=$(fingerprint -f "$release/rollback.yaml")
[[ "$original" == "$candidate" && "$original" == "$previous" ]]
[[ "$(docker inspect -f '{{.Image}}' "$cid")" == "$old" ]]
```

При любой ошибке или расхождении остановись. Повтори проверку перед переключением, если подготовка и запуск разнесены по времени. Согласуй окно обслуживания и проверь отсутствие звонков. Только после этого выполни команды в той же сессии.

```bash
switch_image() {
  "${DC[@]}" -f "$release/$1.yaml" up -d --no-deps --no-build --pull never \
    --wait --wait-timeout 180 "$svc"
}
if ! switch_image draw; then
  switch_image rollback
  exit 1
fi
newcid=$("${DC[@]}" ps -q "$svc")
docker inspect -f '{{.Image}} {{.State.Health.Status}} {{range .Mounts}}{{println .Destination .Source}}{{end}}' "$newcid"
```

Проверь фактический ID нового образа, healthy и прежний источник `/data`. Проверь по реальному адресу сайта TLS, `/api/readyz`, загрузку страницы, версию draw-1.1.0, соединение двух тестовых участников, звук, демонстрацию, чат, карандаш и таймер 40/5 секунд. Если эти проверки не прошли, верни предыдущий образ командой `switch_image rollback` и снова проверь доступность. Если откат тоже не прошёл, сохрани обе версии и сообщи точную ошибку, не удаляя данные.

## 5. Закрепи результат

Сохрани путь к каталогу релиза, теги и точную команду Compose для будущего запуска и отката. Добавь последний `-f "$release/draw.yaml"` в штатную команду деплоя с абсолютным путём и отключи загрузку локального тега из registry. При откате используй вместо него `rollback.yaml`. Не меняй остальные параметры. Учитывай автоматизацию обновлений и очистки образов. Сохраняй старый образ до приёмки. Не выполняй `down -v`, `volume prune` или переинициализацию ключей.

В отчёте укажи проверенную ревизию, версию клиента, изменённый сервис, статус проверки звонка и рабочую команду отката. Отдельно укажи пропущенные проверки. См. [правила объединения Compose](https://docs.docker.com/compose/how-tos/multiple-compose-files/merge/), [параметры up](https://docs.docker.com/reference/cli/docker/compose/up/) и [описание обновления Sozvon](https://github.com/ufna/sozvon/blob/70ad745fe8fb0780c3522b68376e90c8c510f3a3/docs/docker.md#updates-and-backups).
