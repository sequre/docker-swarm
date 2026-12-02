# frozen_string_literal: true

module DockerSwarm
  class Connection
    # HTTP methods safe to retry automatically. POST/PATCH are excluded because
    # replaying after a partial failure can create duplicate resources.
    IDEMPOTENT_METHODS = %i[get head put delete options].freeze

    attr_reader :socket_path, :logger

    def initialize(socket_path, logger)
      @socket_path = socket_path
      @logger = logger
    end

    def request(options = {})
      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      log_event("request_started",
                level: :debug,
                data: options.merge(path: options[:path]))

      method = options[:method].to_s.downcase.to_sym
      idempotent = IDEMPOTENT_METHODS.include?(method)

      request_options = {
        idempotent: idempotent,
        retry_errors: [ Excon::Error::Socket, Excon::Error::Timeout ],
        read_timeout: DockerSwarm.configuration.read_timeout.to_f,
        write_timeout: DockerSwarm.configuration.write_timeout.to_f,
        connect_timeout: DockerSwarm.configuration.connect_timeout.to_f,
        retries: idempotent ? DockerSwarm.configuration.max_retries.to_i : 0
      }.merge(options)

      response = client.request(request_options)

      log_event("request_success",
                data: options.merge(
                  http_status: response.status,
                  duration_s: calculate_duration(start_time)
                ))

      response.body
    rescue => e
      # Excon suele envolver excepciones de middleware en Excon::Error::Socket.
      # Recuperamos la causa original si es una excepción de DockerSwarm.
      actual_error = e.cause.is_a?(::DockerSwarm::Error) ? e.cause : e

      log_event("request_failure",
                level: :error,
                data: options.merge(
                  "exception.type": actual_error.class.name,
                  "exception.message": actual_error.message,
                  duration_s: calculate_duration(start_time)
                ))

      case actual_error
      when ::DockerSwarm::Error
        raise actual_error
      when Excon::Error::Socket
        raise ::DockerSwarm::Error::Communication, "Docker socket error: #{actual_error.message}"
      else
        raise actual_error
      end
    end

    private

    # Le pasa al logger un Hash con los valores completos. Tapar lo sensible y limitar el tamaño es del logger
    # del servicio (exis_ray, ADR-131), no de esta gema. Un error al loguear no corta la request.
    def log_event(event, level: :info, data: {})
      return unless logger
      # Respetar el nivel de log antes de procesar nada
      return if level == :debug && logger.level > Logger::DEBUG

      if level == :debug
        logger.debug { log_payload(event, data) }
      else
        logger.send(level, log_payload(event, data))
      end
    rescue StandardError
      nil
    end

    # El pedido va con sus claves, salvo `body`: para el logger del servicio `body` es el cuerpo del log (OTel),
    # así que el payload de la request va como `request_body`.
    def log_payload(event, data)
      payload = { component: "docker_swarm.connection", event: event, source: "http" }.merge(data)
      payload[:request_body] = payload.delete(:body) if payload.key?(:body)
      payload
    end

    def calculate_duration(start_time)
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time).round(4)
    end

    def common_middlewares
      # Usamos los middlewares por defecto de Excon para garantizar que todas las llaves internas
      # (como :retries_remaining o :instrumentor_name) se inicialicen correctamente.
      Excon.defaults[:middlewares] + [
        Excon::Middleware::RedirectFollower,
        Middleware::RequestEncoder,
        Middleware::LogStreamDemuxer,
        Middleware::ResponseJSONParser,
        Middleware::ErrorHandler
      ]
    end

    def client
      # NO habilitamos el debug de Excon ni le pasamos el logger. El instrumentor
      # de Excon redacta solo Authorization/Proxy-Authorization, NUNCA headers de
      # autenticación custom (p. ej. X-Registry-Auth) → filtraría esa credencial.
      #
      # Nuestro #log_event le pasa el Hash completo al logger del servicio, que
      # es el que tapa lo sensible (exis_ray, ADR-131): headers anidados, el
      # `Data` de un Secret (con `filtered_keys`) y el `"CLAVE=VALOR"` del `Env`.
      #
      # Para wire-debug explícito y consciente del riesgo queda EXCON_DEBUG
      # (mecanismo nativo de Excon, off por defecto).
      options = {
        middlewares: common_middlewares,
        retry_limit: 0
      }

      @client ||= if socket_path.start_with?("unix://")
                    Excon.new("unix:///", options.merge(socket: socket_path.sub(/^unix:\/\//, "")))
      else
                    Excon.new(socket_path, options)
      end
    end
  end
end
