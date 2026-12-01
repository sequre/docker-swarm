---
name: docker-swarm
description: >-
  ORM y cliente API Ruby para Docker Swarm. Expone las primitivas del Docker
  Engine (Service, Node, Task, Container, Network, Volume, Config, Secret,
  Swarm, System, Image) como modelos ActiveModel con CRUD, control de
  concurrencia optimista (Version.Index), retries seguros por método HTTP,
  logging como Hash (lo tapa el logger del servicio: exis_ray) y jerarquía de errores tipada. ACTIVAR
  cuando el caller necesita orquestar Docker desde Ruby — listar/crear/
  actualizar/eliminar recursos del cluster, leer logs de services/tasks/
  containers, hacer health-check del daemon (System.up/info/df), filtrar por
  labels, pullear imágenes (incl. de registries privados vía X-Registry-Auth),
  o capturar errores tipados de Docker (Conflict/NotFound/Communication).
  También cubre containers standalone (no Swarm): crear/correr/limpiar un
  helper container efímero para operar datos on-host. NO activar para builds
  de imágenes (no implementado) ni para Docker Compose (no parsea
  `docker-compose.yml`).
triggers:
  - "DockerSwarm::"
  - "docker-swarm gem"
  - "Docker Engine API desde Ruby"
  - "Service.create / Service.update / Service.restart"
  - "Container.create / Container.start / Container.stop / Container.restart / Container.stats / Container.update"
  - "helper container efímero"
  - "logs de un servicio Docker"
  - "Version.Index"
---

# docker-swarm — Skill

## Qué es / cuándo usar

Gema Ruby que provee ORM `ActiveModel`-compatible sobre Docker Engine API. Cliente HTTP `Excon` directo (Unix socket o TCP). Usá esta dep para orquestación programática de Docker Swarm: lifecycle de recursos, logs, health checks y observabilidad.

No es:
- Build/compose tool — no construye imágenes, no parsea `docker-compose.yml`.
- Driver Kubernetes — sólo Swarm.

## Contrato resumido (piso mínimo)

### Configuración

```ruby
DockerSwarm.configure do |config|
  config.socket_path     = "unix:///var/run/docker.sock"  # o "http://host:2375"
  config.logger          = Rails.logger   # el del servicio, con exis_ray: es el que tapa. Sin logger, la gema no loguea
  config.log_level       = Logger::INFO
  config.read_timeout    = 60.0
  config.write_timeout   = 60.0
  config.connect_timeout = 10.0
  config.max_retries     = 3
end
```

Defaults son razonables: en local sin TLS, no necesitás bloque `configure`.

### Símbolos públicos por modelo

| Modelo | Class methods | Instance methods | Notas |
|---|---|---|---|
| `Service` | `all(filters)`, `find(id)`, `where(filters)`, `create(attrs)` | `update(attrs)`, `restart`, `destroy`, `logs(query)`, `reload`, `persisted?`, `id` | CRUD completo + force-recreate de tasks; `create`/`update` aceptan `registry_auth:` (+ `update`: `registry_auth_from:`) para auth de registry privado; `where(status: true)` puebla `ServiceStatus` (único deseado legible de un service `global`) |
| `Node` | `all(filters)`, `find(id)`, `where(filters)` | `update(attrs)`, `destroy` | No `create` (los nodos se unen fuera de la gema) |
| `Task` | `all(filters)`, `find(id)`, `where(filters)` | `logs(query)`, `reload` | Read-only (generados por orquestador) |
| `Container` | `all(filters)`, `find(id)`, `where(filters)`, `create(attrs)` | `start`, `stop`, `restart(timeout:)`, `stats(params)`, `update(attrs)`, `destroy`, `logs(query)` | `create` manda `name` por query string (`create_query_params`) — en el body Docker lo descarta en silencio. **`stats` fuerza `stream: false`**: con el default la llamada no vuelve. **`update` levanta con payload vacío**, así que `save` sobre un container persistido NO funciona: no se soporta el save genérico (#39) |
| `Image` | `all(filters)`, `find(id)`, `pull(image_reference, registry_auth:)` | `destroy` | **No `create`** (retirado; `Image` ya no es Creatable). `pull` = pull explícito síncrono → `{status, image_ref, digest?}`; **soporta `X-Registry-Auth`** para registries privados |
| `Network` | `all(filters)`, `find(id)`, `create(attrs)` | `update(attrs)`, `destroy` | CRUD completo |
| `Volume` | `all(filters)`, `find(id)`, `create(attrs)` | `destroy` | No `update` (Docker no lo soporta). Respuesta wrapped vía `root_key = "Volumes"` |
| `Config` | `all(filters)`, `find(id)`, `create(attrs)` | `destroy` | No `update` — recrear |
| `Secret` | `all(filters)`, `find(id)`, `create(attrs)` | `destroy` | No `update`. `Data` lo tapa el logger del servicio con `filtered_keys = %w[data]` |
| `Swarm` | `.show` | — | Singleton, sólo info del cluster |
| `System` | `.info`, `.version`, `.up`, `.df` | — | Singleton, health/observabilidad |

Detalle por símbolo en [`docs/glossary/glossary.md`](docs/glossary/glossary.md). Secuencias de operación en [`docs/behavior/behavior.md`](docs/behavior/behavior.md).

### Operaciones típicas

```ruby
# Listar con filtros (serializa como JSON en query param `filters`)
DockerSwarm::Service.all(label: ["env=production"])
DockerSwarm::Node.all(role: ["manager"])
DockerSwarm::Container.all(status: ["running"])

# Listar pidiendo ServiceStatus (query param propio, NO filtro; Engine API >= v1.41)
DockerSwarm::Service.where(status: true).each do |svc|
  svc.ServiceStatus # => { "RunningTasks" => 2, "DesiredTasks" => 3, "CompletedTasks" => 0 } | nil
end

# Lookup graceful (nil si 404)
service = DockerSwarm::Service.find("svc-id")  # => Service | nil

# Crear (auto-reload tras POST para hidratar Spec/Version completos)
svc = DockerSwarm::Service.create(
  Name: "web",
  TaskTemplate: { ContainerSpec: { Image: "nginx:latest" } }
)

# Update atómico (Version.Index extraído automáticamente)
service.update(Mode: { Replicated: { Replicas: 3 } })

# Force-recreate de tasks (equivalente a `docker service update --force`)
service.restart

# Destroy graceful (nil si 404)
service.destroy

# Logs (ya demultiplexados: sin cabeceras de frame)
service.logs(stdout: 1, stderr: 1)

# Health check
DockerSwarm::System.up        # => "OK" si daemon responde
```

### Jerarquía de errores

Todas heredan de `DockerSwarm::Error`. Tres formas de acceso equivalentes: `DockerSwarm::NotFound`, `DockerSwarm::Error::NotFound`, `DockerSwarm::Errors::NotFound`.

| Excepción | Status | Cuándo |
|---|---|---|
| `BadRequest` | 400 | Payload malformado |
| `Unauthorized` | 401 | TLS sin credenciales |
| `Forbidden` | 403 | Permisos insuficientes (ej: swarm op en worker) |
| `NotFound` | 404 | Recurso inexistente (capturado por `find`/`destroy`) |
| `NotAcceptable` | 406 | Headers Accept incompatibles (raro) |
| `RequestTimeout` | 408 | Daemon tardó (subí `read_timeout`) |
| `Conflict` | 409 | Nombre duplicado o `Version.Index` stale |
| `UnprocessableEntity` | 422 | Payload semánticamente inválido |
| `TooManyRequests` | 429 | Rate limiting |
| `InternalServerError` | 500 | Bug Docker o update sin `version` query param |
| `BadGateway` | 502 | Proxy entre cliente y daemon falló |
| `ServiceUnavailable` | 503 | Daemon reiniciando |
| `GatewayTimeout` | 504 | Proxy timeout |
| `Communication` | — | Socket caído / inalcanzable. `cause` mantiene el `Excon::Error` original |

## Gotchas / breaking

- **PascalCase fiel.** Los atributos NO se transforman: `service.Spec`, `service.TaskTemplate`, `service.Version` — no `snake_case`. Indifferent access soportado: `service.Spec[:Name]` ≡ `service.Spec["Name"]`.
- **`Version.Index` obligatorio en updates** (Service/Node/Network). La gema lo extrae automático de `self.Version["Index"]`. Si construís el request por afuera (`DockerSwarm.request`), tenés que pasarlo vos.
- **Retries automáticos sólo en métodos seguros** (GET/HEAD/PUT/DELETE/OPTIONS). POST/PATCH **no** reintentan para evitar duplicados — si el socket se cae durante un `create`, el caller decide qué hacer. Ver §3.5 de `docs/behavior/behavior.md`.
- **`Spec` se mergea con `deep_merge` en updates**, no se reemplaza. Pasale sólo los campos que cambian: `service.update(Mode: {...})`, no `service.update(Spec: {...completo})`.
- **`assign_attributes` muta antes de validar.** Si `update` falla por `valid?` o por el API, la instancia local quedó mutada. Hacé `reload` si necesitás estado limpio.
- **`Container.create` manda el nombre por query string.** Docker **descarta en silencio** un `name:` en el body y responde `201`: el container nace con nombre aleatorio y un reintento duplica en vez de adoptar. La gema lo resuelve sola vía `Container.create_query_params == %w[name]` — pero si armás el request por afuera (`DockerSwarm.request`), el `?name=` es tuyo. Ver ADR-025 cláusula 1 y §3.11 de `docs/behavior/behavior.md`.
- **`where` parte las claves en dos: query params propios vs. `?filters=`.** Solo lo declarado en `index_query_params` viaja en la URL; **todo lo demás se serializa como filtro de Docker**. La lista es **por modelo**: `Container` → `%i[all limit size]`, `Image` → `%i[all digests]`, `Service` → default `+ :status`. Si le pasás un query param propio que el modelo no declara, no llega: va dentro de `filters` y el Engine lo rechaza o lo ignora — sin error que indique que iba en la URL. Los nombres no son globales: `status` es query param en `/services` y **filtro válido** en `/containers/json`. ⚠️ **El default de `Base` (`%i[all force limit since before]`) no matchea ningún listado real** — `since`/`before` son *filtros* donde existen y `force` no es query param de ningún listado; un modelo sin lista propia los rutea a la URL y el Engine **devuelve la lista sin filtrar, sin error** (#35).
- **`ServiceStatus` solo aparece con `Service.where(status: true)`**, y es el **único** lugar donde el Engine publica el deseado de un service en modo `global` (un replicado lo tiene en `Spec.Mode.Replicated.Replicas`; un global no tiene ese campo). Sin `DesiredTasks` un global corriendo en 2 de 3 nodos elegibles es indistinguible de uno sano. Requiere API ≥ v1.41 y **degrada en silencio**: la gema no fija `?version=`, así que en un Engine anterior el parámetro se ignora y `ServiceStatus` llega `nil` — no hay señal de "no soportado", el consumidor tiene que tolerarlo. Y **`DesiredTasks: 0` no es "sin nodos elegibles"**: en un `global` recién creado el Engine publica los tres contadores en 0 y calcula el deseado después (~1s, medido), así que hay una ventana donde `RunningTasks == DesiredTasks == 0` y comparar los dos números miente — tratá `DesiredTasks.positive?` como precondición para decidir salud. Ver §3.12 de `docs/behavior/behavior.md`.
- **`logs` devuelve texto ya demultiplexado.** Sin TTY el Engine enmarca cada fragmento con 8 bytes de cabecera; `Middleware::LogStreamDemuxer` los saca en `Container`, `Service` y `Task`. Dos consecuencias: **`stdout` y `stderr` vienen intercalados** en un solo String (si necesitás un dato puntual, delimitalo en origen desde el `Cmd`), y **un frame partido entre chunks no se reensambla** — el demux es todo-o-nada, así que ante cualquier inconsistencia te devuelve el body intacto en vez de texto a medias. Con `follow: 1` el body no llega completo, así que no esperes demux ahí.
- **`Image.create` retirado (breaking).** Ya no existe (`Image` dejó de ser Creatable; el `create` estaba roto y sin consumidores). Usá `Image.pull(image_reference, registry_auth:)`.
- **Auth de registry privado soportado** vía credencial opaca base64url en `registry_auth:` — `Image.pull(ref, registry_auth:)`, `Service.create(..., registry_auth:)` y `Service#update(..., registry_auth:` / `registry_auth_from:)`. Viaja por header `X-Registry-Auth` (o query `registryAuthFrom`: `spec`\|`previous-spec`, excluyentes); la gema no la mintea ni decodifica. Ver flujos 3.9/3.10 de `docs/behavior/behavior.md`.
- **`destroy` es graceful con 404** (retorna `nil`), no con 409. Si el recurso está en uso, `Conflict` se propaga.
- **Logs: la gema no tapa.** Le pasa un `Hash` completo al logger; lo sensible lo tapa el logger del servicio (exis_ray, ADR-131), que tiene que declarar `filtered_keys = %w[data]` para el `Data` de los Secrets.

## Testing

Mockear `DockerSwarm::Api.request`:

```ruby
expect(DockerSwarm::Api).to receive(:request).with(
  hash_including(action: DockerSwarm::Api::ENDPOINTS[:services][:show])
).and_return({ "ID" => "svc-1", "Spec" => { "Name" => "web" }, "Version" => { "Index" => 1 } })

service = DockerSwarm::Service.find("svc-1")
```

Para `create`: mockear **dos** llamadas (POST + show de reload). Para errores: `and_raise(DockerSwarm::NotFound)` etc.

## Integración (Rails)

```ruby
# config/initializers/docker_swarm.rb
DockerSwarm.configure do |config|
  config.socket_path = ENV.fetch("DOCKER_URL", "unix:///var/run/docker.sock")
  config.logger      = Rails.logger
  config.log_level   = Rails.logger.level
end
```

Los eventos salen como `Hash` (`{component: "docker_swarm.connection", event: "request_success", ...}`), con los valores completos. **La gema no tapa nada**: configurá como logger el del servicio con exis_ray (≥ sequre/exis_ray#24) y `filtered_keys = %w[data]`; con un `Logger` común, `X-Registry-Auth`, `Env` y el `Data` de los Secrets salen en claro.

## Índice de artefactos

- [`docs/interface/interface.md`](docs/interface/interface.md) — API Ruby pública (11 modelos + `Base` + concerns + `Api`/`Connection`). La tabla de símbolos de arriba es el resumen; el detalle por símbolo acá.
- [`docs/errors/errors.md`](docs/errors/errors.md) — jerarquía de excepciones + mapeo status HTTP → excepción. La tabla de errores de arriba es el resumen.
- [`docs/consumed/docker-engine-api.md`](docs/consumed/docker-engine-api.md) — superficie del Docker Engine API consumida (`Api::ENDPOINTS`) + política de retry estructural.
- [`docs/glossary/glossary.md`](docs/glossary/glossary.md) — definición de términos (primitivas Docker + conceptos internos).
- [`docs/behavior/behavior.md`](docs/behavior/behavior.md) — secuencias load-bearing (create+reload, update+Version, retry-policy, error-mapping, etc.).
- [`docs/config/configuracion.md`](docs/config/configuracion.md) — inventario de configuración runtime (7 opciones del bloque `configure`, sin env vars, ninguna secreta). El bloque de arriba es el resumen; shape/defaults/consumidores en el detalle.
- [`docs/topology/topology.md`](docs/topology/topology.md) — dependencias runtime (3) + grafo de contexto.
- [`docs/test/testing.md`](docs/test/testing.md) — estructura de la suite RSpec (unit + integration) y comandos de corrida.
- [`docs/release/release.md`](docs/release/release.md) — canal de publicación (tag `v*` → RubyGems) + deploy/rollback/ambientes.
- `docs/data/` — `n/a` (gema sin DB).
- `docs/api/` (operaciones), `docs/events/` — `n/a` (la gema no expone superficie HTTP/CLI/eventos propia; su superficie pública es la interfaz Ruby).
- `docs/security/`, `docs/multi-tenancy/`, `docs/data-lifecycle/` — `n/a` (sin authn/authz propios —la frontera auth-hacia-Docker está en `docs/consumed` §a—; gema stateless sin scope de tenant; sin persistencia/PII/retención).

## Versionado del contrato

Este SKILL.md viaja version-locked con el release de la gema (`gemspec.files` incluye `skill/**/*`). Para consumir desde otro proyecto: el agente lee `Gem.loaded_specs["docker-swarm"].gem_dir + "/skill/SKILL.md"`. Links relativos del paquete del release; no `HEAD`/branch.
