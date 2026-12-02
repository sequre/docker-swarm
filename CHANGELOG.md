# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Correcciones
- **`Connection#log_event` cumple el contrato del evento de log del fleet** (#55, `sequre/hefesto` ADR-132): todos los niveles arman el `Hash` dentro del bloque (antes sólo `debug`; `info` y `error` lo armaban aunque el nivel estuviera apagado) y el evento ya no lleva las claves `nil` (p. ej. un `query: nil`). Los eventos y sus claves no cambian. — @gedera

## [1.0.0] — 2026-12-02

### ⚠️ Cambios de comportamiento — requiere un logger que tape (major)
- **La gema deja de tapar y de formatear: le pasa al logger un `Hash` con los valores completos** (#50, ADR-131 de `sequre/hefesto`). `Connection` (`request_started`, `request_success`, `request_failure`) llama a `logger.<nivel>(Hash)`. Tapar lo sensible y limitar el tamaño es del logger del servicio.
  - **Requiere `exis_ray` con filtro por servicio (≥ la versión de sequre/exis_ray#24) y `config.filtered_keys = %w[data]`.** Sin un logger que tape, **los valores salen completos**: el `Data` de los Secrets, el header `X-Registry-Auth` y el `Env` de los ContainerSpec, incluidas claves PEM.
  - Con ese exis_ray, lo que tapaba esta gema se sigue tapando (medido): `X-Registry-Auth` (contiene `auth`), `Data` (con `filtered_keys`), y cada elemento de `Env` con nombre sensible, entero aunque el valor tenga espacios o varias líneas.
  - El payload de la request se loguea como **`request_body`** (antes `body`): para el logger `body` es el cuerpo del log (OTel).
  - Se eliminan `DockerSwarm::LogHelper` (`sanitize`, `redact_kv_string`, `format_kv`, `SENSITIVE_KEYS`): no tenía usos fuera de la gema (grep en los clones del fleet: 0).
  - Un error al loguear no corta la request (`Connection#log_event` lo rescata).
  - **Se elimina el log `business_error` de `Middleware::ErrorHandler`: nunca se emitía.** Leía `env[:logger]`, que nadie carga (a propósito no se le pasa el logger a Excon). Medido en 0.12.0 con un 404: sale `request_failure`, `business_error` no. El error sigue en el log por `request_failure` (clase y mensaje). No cambia lo que se ve.
  - **`request_failure` usa los nombres de OpenTelemetry:** `error` → **`exception.type`** y `message` → **`exception.message`**, como `exis_ray` y `bug_bunny` 6.0. Un panel que lea `error`/`message` de este evento tiene que pasar a los nombres nuevos.
  - **Sin logger por defecto** (antes `Logger.new($stdout)`): sin `config.logger`, la gema no loguea nada. Con el default viejo, el Hash completo (con el `Data` de los Secrets y el `Env`) salía por la salida estándar. Quien quiera ver los logs tiene que pasar su logger: en el fleet, `box_cluster_manager` ya pasa `Rails.logger`; `box_manager_service` y `agent` declaran la gema pero no la llaman.

## [0.12.0] — 2026-08-18

### Nuevas funcionalidades
- **`Container` gana `#update`, `#restart` y `#stats`** (#39). Las tres faltaban, y `Base#method_missing` hacía que la ausencia **no se notara**: devolvía `nil` sin levantar y `respond_to?` decía `true`, así que un consumidor no podía distinguir *"se hizo"* de *"no existe la implementación"*. Aguas abajo eso salía como `200 OK` con cuerpo nulo (`sequre/box_cluster_manager#43`) — @gedera
  - **`#stats` fuerza `stream: false`, y eso es lo que hace que el método vuelva.** El endpoint streamea por default: medido contra un Engine **29.7.2**, sin ese parámetro emite un objeto por segundo y **la conexión no cierra**. En una llamada RPC cuelga, y el modo de falla no es un error sino una espera. El parámetro se **mergea** en vez de reemplazarse —a diferencia de `Loggable#logs`—, así que un caller que pasa su propio hash cambia qué mide, no se queda esperando; `stats(stream: true)` sigue disponible a propósito.
  - **`#restart(timeout: nil)`** pega al endpoint real. **No** copia a `Service#restart`, que simula el reinicio incrementando `ForceUpdate` *porque los services de Swarm no tienen endpoint de restart*; los containers sí. Sin `timeout` no se manda `?t=`, que **no** es lo mismo que mandar `0`.
  - **`#update` NO usa `Concerns::Updatable`.** Ese concern manda `?version=<Version.Index>` para la concurrencia optimista de *services*; el update de un container es otro endpoint —límites de recursos— que no tiene ese parámetro y lo **ignoraría en silencio**. Devuelve el **cuerpo** del Engine (`Warnings`), no un booleano: ahí avisa cuando un límite no se pudo aplicar. Y hace `reload` en vez de `assign_attributes`, porque el payload es plano (`Memory`) y el objeto lo tiene anidado (`HostConfig.Memory`) — asignarlo crearía un atributo fantasma.
  - `Api::ENDPOINTS[:containers]` pasa de 7 a 10 rutas.

### Cambios de comportamiento
- **`save` sobre un `Container` ya persistido ahora levanta `ArgumentError`; antes devolvía `nil`** (#39). `Concerns::Creatable#save` llama `update(registry_auth:)` **sin atributos** cuando el objeto está persistido, así que el payload quedaba vacío — y el Engine **acepta el body vacío respondiendo `200 OK` sin aplicar nada** (medido). O sea que `c.Memory = X; c.save` perdía el cambio sin un solo error. **El `save` genérico no se soporta a propósito:** `POST /containers/{id}/update` no es *"guardar el objeto"*, y derivar el payload de los atributos locales exigiría una whitelist de campos que driftea contra la API. El mensaje del error redirige a `update("Memory" => …)`.
  - **Alcance verificado antes de tomar la decisión:** ningún consumidor del fleet ni ningún spec de la gema llama `.save` sobre un container. Para el resto de los modelos no cambia nada — @gedera

### Seguridad
- **`Container#update` descarta `registry_auth`/`registry_auth_from` sobre el hash ya mergeado**, no sólo sobre los kwargs (#39). Una credencial pasada en el hash **posicional** habría viajado en el payload al Engine y aparecido en el log de `request_success` (`body=…`). Es la misma clase de fuga que corrigió #24 por el otro lado, en el camino nuevo — @gedera

### Documentación
- Seis capas movidas con la superficie nueva: `interface`, `consumed` (3 endpoints), `test`, `glossary`, `behavior` (**flujo 3.13**: el payload vacío que el Engine acepta, con la rama `save` → `ArgumentError`) y `errors` §4 (el tercer sitio que eleva `ArgumentError`). Los compuestos (`README.md`, `skill/SKILL.md`, el stanza de `AGENTS.md`) reindexados, con el conteo de flujos **12 → 13** — @gedera
- `docs/consumed/` §c dejaba de ser cierta como generalización: la frase del `?version=` se escribió para `Service#update` y ahora hay un `update` que **no** lo lleva. Sujeto calificado — @gedera
- `docs/release/` §a: el campo `versión actual` venía **stale en `0.10.0`** con la gema ya en `0.11.0`. Corregido, y declarado que a ese campo lo invalida **todo** release por construcción — @gedera


## [0.11.0] — 2026-08-07

### Correcciones
- **`Container.where(since:)` / `where(before:)` filtran de verdad, y `size` llega al Engine** (#35). Las dos claves son **filtros** de `GET /containers/json` según el spec v1.41 (`ContainerList`), no query params, pero el default de `Base.index_query_params` las ruteaba a la URL: el Engine **las ignoraba y devolvía la lista sin filtrar, sin ningún error** — resultado incorrecto silencioso. Y `size` (query param propio, pide el tamaño de los archivos del container) viajaba dentro de `?filters=` como filtro inválido. `Container` ahora declara `%i[all limit size]` — @Pslp
  - **Mismo bug en `Image`**, con la misma evidencia: `/images/json` declara `all` y `digests` como query params propios y lista `before`/`since` entre sus filtros. `Image` ahora declara `%i[all digests]`.
  - **Cambio de comportamiento observable:** `Container.where(since: id)` antes devolvía **todos** los containers y ahora filtra. Si algún consumidor compensaba filtrando en Ruby, el resultado no cambia; si dependía de recibir la lista completa, cambia.
  - `Base` **no** se toca: su default (`%i[all force limit since before]`) no matchea el listado de ningún recurso, pero limpiarlo convertiría no-ops silenciosos en filtros inválidos hacia el Engine para los 7 modelos que hoy no declaran lista propia. Queda como decisión aparte.

### Mejoras internas
- Bump `activesupport` y `activemodel` 8.1.3 → 8.1.3.1 (#25) — @dependabot. Las release notes de 8.1.3.1 declaran "No changes" para Active Support y Active Model: es el patch de la familia Rails, sin cambios propios en las dos gemas que la gema usa.
- Bump `excon` 1.5.0 → 1.6.0 (#20) — @dependabot. Verificado con la suite completa (203 ejemplos, incluida la integración contra un swarm real), no solo con el subconjunto de CI.
- Bump `actions/checkout` 6 → 7 en `main.yml` y `release.yml` (#14) — @dependabot.
- `docs/topology/topology.md`: versiones resueltas de las tres dependencias runtime al día.

## [0.10.0] — 2026-08-05

### Nuevas funcionalidades
- **`Service.where(status: true)` puebla `ServiceStatus`** (#22). `status` es un query param **propio** de `GET /services` (Engine API ≥ v1.41), no un filtro, y hasta ahora la gema no tenía forma de mandarlo: caía en el JSON de `?filters=`, donde el Engine no lo acepta como filtro de `/services`. Con esto cada elemento del listado trae `ServiceStatus` (`RunningTasks` · `DesiredTasks` · `CompletedTasks`), que es el **único** lugar donde el Engine publica el deseado de un service en modo `global` — un replicado lo expone en `Spec.Mode.Replicated.Replicas`, pero para un global ese campo no existe. Sin `DesiredTasks` un global corriendo en 2 de 3 nodos elegibles es indistinguible de uno sano: solo se detecta el caso extremo de cero tasks — @Pslp
  - La whitelist de query params del listado sale a `Base.index_query_params` (default `%i[all force limit since before]`, **override por modelo**), y `Service` la extiende con `:status`. Se resuelve así, y **no** subiendo `status` a `Base`, porque en `/containers/json` `status` **sí** es un filtro válido (`running`, `exited`, …): globalizarlo lo sacaría del `?filters=` y rompería `Container.where(status: "running")`. Hay un spec de regresión que lo fija.
  - **Compatible hacia atrás:** sin pasar `status` el listado no cambia. Y **degrada en silencio**: la gema no fija `?version=`, así que en un Engine por debajo de v1.41 el parámetro se ignora sin error y `ServiceStatus` llega ausente → el consumidor tiene que tolerar `nil`, no hay señal de "no soportado".
  - **Trampa del consumidor:** en un service `global` recién creado `DesiredTasks` vale **0** — el Engine publica los contadores antes de evaluar los nodos elegibles y lo completa ~1s después (medido contra un Engine `1.54`). En esa ventana `RunningTasks == DesiredTasks == 0`, así que comparar los dos números para decidir salud miente; `DesiredTasks.positive?` va como precondición. Documentado en `docs/consumed/` y `skill/SKILL.md`.

## [0.9.0] — 2026-08-03

### Nuevas funcionalidades
- `Container` pasa a incluir `Concerns::Creatable`: la gema ya puede **crear** containers, no solo operar los existentes. El nombre viaja por **query string** (`POST /containers/create?name=`), que es donde el Engine lo espera — en el body lo descarta en silencio y responde `201`, dejando el container con nombre aleatorio. `Concerns::Creatable` gana `create_query_params` (default `[]`, override por modelo; `Container` declara `%w[name]`) y `query_params_for_docker`; `save` los manda en la URL y los excluye del payload. Implementa ADR-025 cláusula 1 — @gedera

### Breaking changes
- **`logs` devuelve texto demultiplexado.** Sin TTY el Engine enmarca cada fragmento con 8 bytes de cabecera (tipo de stream · relleno · tamaño big-endian); el nuevo `Middleware::LogStreamDemuxer` los saca, así que `Loggable#logs` entrega texto limpio en `Container`, `Service` y `Task`. **Cambia el valor de retorno** para cualquier consumidor que hoy reciba el body crudo. Un stream sin framing (TTY) pasa intacto. Implementa ADR-025 cláusula 3 — @gedera
  - El dispatch **no** se decide solo por `Content-Type`: `application/vnd.docker.multiplexed-stream` existe desde la **API v1.42**, y antes un stream multiplexado viajaba igual como `application/vnd.docker.raw-stream`. Como la gema no fija `?version=`, un Engine que tope en v1.41 devuelve `raw-stream` **con** framing. Ante `raw-stream` el middleware valida la **forma del frame** y solo demultiplexa si la cadena cierra de punta a punta; ante cualquier inconsistencia devuelve el body intacto. Registrado en **ADR-027**, que corrige un dato de apoyo del §Alternativas de ADR-025 **sin** superseder su Decisión.

### Seguridad
- **`LogHelper.sanitize` redacta los secretos que viajan como `"CLAVE=VALOR"` en `Env`** (#24). Antes redactaba solo por **clave de hash**: un String caía al `else` y pasaba intacto, y el `Env` de un `ContainerSpec` es un **array de strings** `"CLAVE=VALOR"` donde el nombre del secreto vive *dentro* del elemento. Como `"Env"` tampoco matchea `SENSITIVE_KEYS`, el valor de todo secreto pasado por variable de entorno **se logueaba entero en `request_success` — camino feliz, nivel INFO** — en cada create/update de un service. Se agrega `redact_kv_string` y una rama `when String`: si la parte izquierda matchea `SENSITIVE_KEYS` se reemplaza el valor y **se conserva el nombre** (saber qué secreto apareció es diagnóstico útil; su valor no). El regex usa `[^=]+` a la izquierda para no partir en un `=` del valor (base64, URLs) y `/m` para valores multilínea. Afecta a **todas** las versiones anteriores — @Pslp
  - **Hueco declarado, no cubierto por este fix:** `private_key` **no está** en `SENSITIVE_KEYS`, así que un PEM con ese nombre sigue saliendo en claro (hay un spec que lo fija como comportamiento conocido). Ampliar la lista va aparte: cambia la redacción para todos los consumidores.

### Otros cambios
- `spec.homepage` del gemspec pasa a `https://github.com/sequre/docker-swarm` (#27): el repo se transfirió de la cuenta personal `gedera` a la org `sequre`. De ahí derivan los cuatro metadata URIs (`source_code_uri`, `changelog_uri`, `bug_tracker_uri`, `documentation_uri`), así que desde esta versión apuntan a la ubicación nueva. Las versiones ya publicadas conservan la URL anterior — las salva el redirect de GitHub — @gedera

## [0.8.0] — 2026-07-22

### Nuevas funcionalidades
- `Service.create`/`Service#update`: soporte de autenticación de registry privado — `registry_auth` viaja en el header `X-Registry-Auth` y `registry_auth_from` (`spec`|`previous-spec`) en la query `registryAuthFrom` del update; mutuamente excluyentes y validados antes del request. La credencial nunca toca el payload ni el estado del modelo (helper `RegistryAuth`) — @Pslp
- `Image.pull`: pull explícito síncrono (consume el stream NDJSON hasta EOF, eleva error tipado ante `error`/`errorDetail`, devuelve `{status: :pulled, image_ref:, digest?}` sin `find`; el digest sale del frame `Digest: sha256:…`, verificado contra Docker 29.5.3). **Capacidad sin consumidor activo hoy**: el deploy de imágenes privadas se autentica vía `Service.create` (X-Registry-Auth distribuido a los nodos por Swarm), no por pull explícito. `Image.pull` queda disponible para un futuro requerimiento (pre-pull / warm-cache) — @Pslp

### Breaking changes
- `Image` deja de incluir `Creatable`: se retira `Image.create` (roto y sin consumidores) en favor de `Image.pull`. `Image` conserva `Deletable` y el listado — @Pslp

### Seguridad
- `LogHelper` sanitiza recursivamente los headers de autenticación (`X-Registry-Auth`, `Authorization`) para no filtrar credenciales en logs de wire-debug — @Pslp

## [0.7.2] — 2026-06-29

### Documentación
- Regenerar la capa de configuración conforme RFC-012 (`docs/config/configuracion.md`): inventario de las 7 opciones runtime del bloque `configure`, sin env vars, ninguna secreta — @Gabriel
- Reindexar `skill/SKILL.md` §4 para apuntar al nuevo artefacto de configuración — @Gabriel
- Instaurar `AGENTS.md` (stanza "Mapa de conocimiento") y normalizar `skills.yml` al molde fleet — @Gabriel

### Mejoras internas
- Bump excon 1.4.2 → 1.5.0 — @Gabriel

## [0.7.1] — 2026-05-29

### Correcciones
- `Updatable#update`: captura `Version.Index` **antes** de `assign_attributes` para evitar que un payload con versión desactualizada pise el índice real del nodo y provoque `update out of sequence` en Docker — @Pablo

## [0.7.0] — 2026-05-21

### Breaking changes
- `Connection#request`: retries automáticos sólo en métodos seguros (GET/HEAD/PUT/DELETE/OPTIONS). POST/PATCH ya **no** reintentan para evitar recursos duplicados ante caída de socket — @Gabriel
- `Base#assign_attributes`: rama muerta que aceptaba no-Hash ahora levanta `ArgumentError` con mensaje claro — @Gabriel
- Ruby floor: `>= 3.2.0` (antes `>= 2.7.0`), alineado con `activesupport` 8.1 — @Gabriel

### Correcciones
- `Connection#request`: clasificación de errores por `is_a?(DockerSwarm::Error)` en vez de `class.name.include?`, evita falsos positivos con clases externas — @Gabriel
- `LogHelper::SENSITIVE_KEYS`: `data` ahora se matchea con `\b` para no filtrar `metadata`, `database` u otras claves legítimas — @Gabriel

### Documentación
- Re-estructura completa bajo skills `dev-*` (RFC-001/007/008/009/010): nuevos `docs/glossary/glossary.md` (20 términos) y `docs/behavior/behavior.md` (8 flujos load-bearing con Mermaid). `README.md` minimal-control y `skill/SKILL.md` con frontmatter, contrato resumido, version-lock — @Gabriel
- Eliminados docs ad-hoc pre-estándar (`docs/{api,configuration,errors,models,testing}.md` y `skill/references/`) — @Gabriel

### Mejoras internas
- CI: tests unitarios en `bundle exec rspec --tag ~type:integration` para que el build verde sea significativo sin Docker disponible — @Gabriel
- Gemspec: `metadata` con `changelog_uri`/`bug_tracker_uri`/`documentation_uri`/`rubygems_mfa_required` version-locked; `LICENSE`, `CHANGELOG.md` y `docs/**/*` incluidos en `spec.files` para que viajen con el release — @Gabriel
- `LICENSE` (MIT) agregado al repo — @Gabriel
- Removido `debug_docker.rb` del repo (artefacto de desarrollo) — @Gabriel

## [0.6.0] - 2026-04-08

### Nuevas funcionalidades
- `Service#restart`: reinicia un servicio incrementando `ForceUpdate` en el `TaskTemplate`, equivalente a `docker service update --force` — @Gabriel

## [0.5.4] - 2026-04-07

### Correcciones
- `Inspectable`: todos los atributos deben usar `send(:attr)` para invocar métodos dinámicos — @Gabriel

## [0.5.3] - 2026-04-07

### Mejoras internas
- `Inspectable` ahora muestra todos los atributos (ID, Name, CreatedAt, UpdatedAt, Version, Spec) — @Gabriel

## [0.5.2] - 2026-04-07

### Correcciones
- Fix en `Inspectable`: usar `send(:ID)` en vez de `ID` directamente para evitar `NameError` por interpretación como constante — @Gabriel

## [0.5.1] - 2026-04-06

### Mejoras internas
- Refactor de logs en `Connection`: cambio de `duration_ms` a `duration_s` y de `status` a `http_status` para alinearse con estándares de observabilidad — @Gabriel
- Precisión de duración mejorada usando segundos con 4 decimales — @Gabriel
- Reestructuración de `skills.yml` para soportar variables de entorno en agentes y nuevas skills — @Gabriel

## [0.5.0] - 2026-04-04

### Nuevas funcionalidades
- Skill de conocimiento empaquetada (`skill/`) para consumo via `skill-manager sync` — @Gabriel
- Helper de testing documentado (`DockerSwarmHelpers`) con `stub_docker_find` y `stub_docker_list` — @Claude

### Mejoras internas
- README reescrito con instalación, más ejemplos de uso, y sección Documentación linkeando a `docs/` — @Claude
- `docs/testing.md` reescrito: mockeo de CRUD, errores, helper reutilizable — @Claude
- `docs/errors.md` completado con errores faltantes (NotAcceptable 406, RequestTimeout 408, BadGateway 502) — @Claude
- Cross-references bidireccionales entre todos los docs — @Claude
- Centralización de logging en `LogHelper` con masking de campo `Data` para Secret/Config — @Gabriel
- Gemspec actualizado para empaquetar `skill/**/*` en el `.gem` — @Claude

## [0.4.0] - 2026-03-31

### Nuevas funcionalidades
- Dependabot configurado para actualizaciones semanales de gemas y mensuales de GitHub Actions — @Gabriel
- Integración de `rubocop-rails-omakase` y verificación RuboCop en CI — @Gabriel
- Tests de infraestructura robustos para `Connection`, `Configuration` y Middlewares — @Gabriel
- Documentación YARD en todos los modelos y componentes core — @Gabriel
- Concern `Inspectable` para inspección legible en consola (ID, Name, Image) — @Gabriel

### Mejoras internas
- Memoización de accessors en `Base` para optimizar procesamiento de recursos — @Gabriel
- Refactor de logs a `Concerns::Loggable` para DRY en Service, Task y Container — @Gabriel
- Branch default renombrado de `master` a `main` — @Gabriel

### Correcciones
- Casting automático de timeouts y retries para prevenir `TypeError` con ENV variables — @Gabriel
- Orden de carga interno reorganizado para resolver issues de inicialización — @Gabriel

## [0.3.0] - 2026-03-31

### Nuevas funcionalidades
- Timeouts y retries configurables: `read_timeout`, `write_timeout`, `connect_timeout`, `max_retries` — @Gabriel
- `RequestEncoder` soporta `application/x-www-form-urlencoded` y `multipart/form-data` — @Gabriel
- `ResponseJSONParser` aplica `with_indifferent_access` recursivo en Arrays — @Gabriel

## [0.2.0] - 2026-03-31

### Nuevas funcionalidades
- Logging estructurado KV (`component`, `event`, `source`, `duration_ms`) estándar Wispro — @Gabriel
- Reloj monotónico para medición precisa de duración de requests — @Gabriel
- Masking automático de claves sensibles en logs — @Gabriel
- Soporte para Unix sockets y HTTP/TCP via `socket_path` — @Gabriel
- `Network.update` implementado — @Gabriel
- `log_level` configurable en runtime — @Gabriel
- Error `TooManyRequests` (429) — @Gabriel
- Tests de integración para Service, Node, Task, Swarm, System, Image y Container — @Gabriel

### Mejoras internas
- Modelos movidos a `lib/docker_swarm/models/` — @Gabriel
- `Base.all` normalizado para respuestas envueltas (`root_key`) — @Gabriel
- Método `logs` estandarizado a nivel de instancia — @Gabriel
- `Swarm` y `System` heredan de `Base` con atributos dinámicos — @Gabriel
- Jerarquía de errores reestructurada bajo `DockerSwarm::Error` con aliases — @Gabriel

### Correcciones
- Excon ya no envuelve excepciones de negocio en `Excon::Error::Socket` — @Gabriel
- `Volume.all` corregido para la respuesta envuelta de Docker — @Gabriel
- `Gateway_Timeout` renombrado a `GatewayTimeout` — @Gabriel
- Entry point `lib/docker-swarm.rb` agregado para Bundler/Rails — @Gabriel
- Validaciones de `Service` relajadas para flexibilidad en tests — @Gabriel

---

## [0.1.0] - Early 2026
- Release inicial con ORM básico para Services, Networks y Volumes — @Gabriel
