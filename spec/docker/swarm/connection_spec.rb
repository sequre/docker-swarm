# frozen_string_literal: true

require "spec_helper"

RSpec.describe DockerSwarm::Connection do
  # Logger real que guarda [severidad, Hash] de cada evento, sin formatear.
  let(:logged) { [] }
  let(:logger) do
    entries = logged
    Logger.new(StringIO.new).tap do |l|
      l.level = Logger::INFO
      l.formatter = lambda do |severity, _time, _prog, msg|
        entries << [ severity, msg ]
        ""
      end
    end
  end
  let(:socket_path) { "unix:///var/run/docker.sock" }
  let(:connection) { described_class.new(socket_path, logger) }
  let(:excon_double) { instance_double(Excon::Connection) }
  let(:response_double) { instance_double(Excon::Response, status: 200, body: "{}") }

  before do
    allow(Excon).to receive(:new).and_return(excon_double)
    allow(excon_double).to receive(:request).and_return(response_double)
  end

  def event(name)
    logged.map(&:last).find { |msg| msg.is_a?(Hash) && msg[:event] == name }
  end

  describe "#request" do
    it "loguea el éxito como un Hash, con component y event primero" do
      connection.request(method: :get, path: "/info")

      severity, payload = logged.find { |_, msg| msg[:event] == "request_success" }
      expect(severity).to eq("INFO")
      expect(payload).to include(component: "docker_swarm.connection", event: "request_success", source: "http",
                                 method: :get, path: "/info", http_status: 200)
      expect(payload.keys.first(2)).to eq(%i[component event])
    end

    # Contrato del evento (sequre/hefesto conventions/logging.md, #55): las claves nil se omiten.
    it "no manda claves nil al logger" do
      connection.request(method: :get, path: "/info", query: nil, body: nil)

      expect(event("request_success")).not_to include(:query, :request_body)
      expect(event("request_success").values).not_to include(nil)
    end

    it "no arma el Hash del evento si el nivel está apagado" do
      logger.level = Logger::WARN
      allow(connection).to receive(:log_payload).and_call_original

      connection.request(method: :get, path: "/info")

      expect(connection).not_to have_received(:log_payload)
    end

    it "control: con el nivel prendido, arma el Hash del evento" do
      allow(connection).to receive(:log_payload).and_call_original

      connection.request(method: :get, path: "/info")

      expect(connection).to have_received(:log_payload).with("request_success", anything)
    end

    it "marks GET requests as idempotent with retries" do
      expect(excon_double).to receive(:request).with(hash_including(idempotent: true, retries: 3))
      connection.request(method: :get, path: "/info")
    end

    it "does not retry POST requests to avoid duplicate side-effects" do
      expect(excon_double).to receive(:request).with(hash_including(idempotent: false, retries: 0))
      connection.request(method: :post, path: "/services/create", body: { Name: "x" })
    end

    it "does not retry DELETE-like writes via PATCH" do
      expect(excon_double).to receive(:request).with(hash_including(idempotent: false, retries: 0))
      connection.request(method: :patch, path: "/whatever")
    end

    # Tapar es del logger del servicio (exis_ray, ADR-131): la gema le pasa el valor completo.
    it "le pasa los valores completos al logger, sin tapar" do
      connection.request(method: :post, path: "/auth", password: "secret123")

      expect(event("request_success")).to include(password: "secret123")
    end

    # El header con la credencial debe llegar a Excon...
    it "forwardea el header X-Registry-Auth al cliente Excon" do
      expect(excon_double).to receive(:request).with(
        hash_including(headers: { "X-Registry-Auth" => "opaque-cred" })
      )
      connection.request(method: :post, path: "/services/create",
                         headers: { "X-Registry-Auth" => "opaque-cred" })
    end

    # ...y le llega completo al logger del servicio, que es el que lo tapa (exis_ray: la clave contiene "auth").
    it "le pasa X-Registry-Auth al logger en el log de éxito" do
      connection.request(method: :post, path: "/services/create",
                         headers: { "X-Registry-Auth" => "opaque-cred" })

      expect(event("request_success")).to include(headers: { "X-Registry-Auth" => "opaque-cred" })
    end

    it "le pasa X-Registry-Auth al logger en el log de fallo" do
      allow(excon_double).to receive(:request).and_raise(Excon::Error::Socket.new(Exception.new("fail")))
      expect do
        connection.request(method: :post, path: "/services/create",
                           headers: { "X-Registry-Auth" => "opaque-cred" })
      end.to raise_error(DockerSwarm::Error::Communication)

      expect(event("request_failure")).to include(headers: { "X-Registry-Auth" => "opaque-cred" })
    end

    it "includes duration_s in logs" do
      connection.request(method: :get, path: "/info")

      expect(event("request_success")[:duration_s]).to be_a(Numeric)
    end

    # El cliente Excon NO debe recibir debug_* ni logger — su instrumentor
    # filtraría headers de auth custom (X-Registry-Auth). El logging seguro es el nuestro.
    it "crea el cliente Excon sin habilitar su debug ni pasarle el logger" do
      expect(Excon).to receive(:new) do |_url, opts|
        expect(opts).not_to have_key(:debug_request)
        expect(opts).not_to have_key(:debug_response)
        expect(opts).not_to have_key(:logger)
        excon_double
      end
      connection.request(method: :get, path: "/info")
    end

    it "loguea el payload como request_body, como Hash y no como el body del log" do
      connection.request(method: :post, path: "/secrets/create", body: { "Name" => "db", "Data" => "c2VjcmV0" })

      expect(event("request_success")).to include(request_body: { "Name" => "db", "Data" => "c2VjcmV0" })
      expect(event("request_success")).not_to have_key(:body)
    end

    it "no loguea request_started si el nivel no es debug" do
      connection.request(method: :get, path: "/info")

      expect(event("request_started")).to be_nil
    end

    it "loguea request_started en debug cuando el nivel lo pide" do
      logger.level = Logger::DEBUG
      connection.request(method: :get, path: "/info")

      severity, payload = logged.find { |_, msg| msg[:event] == "request_started" }
      expect(severity).to eq("DEBUG")
      expect(payload).to include(path: "/info")
    end

    it "no corta la request si el logger falla" do
      allow(logger).to receive(:info).and_raise(IOError, "disco lleno")

      expect(connection.request(method: :get, path: "/info")).to eq("{}")
    end

    # `to_stdout_from_any_process`: un Logger guarda el $stdout de cuando se creó, y `to_stdout` no lo ve.
    it "con la configuración por defecto no escribe nada, tampoco el Data de un Secret" do
      quiet = described_class.new(socket_path, DockerSwarm::Configuration.new.logger)

      expect do
        quiet.request(method: :post, path: "/secrets/create", body: { "Name" => "db", "Data" => "c2VjcmV0" })
      end.not_to output.to_stdout_from_any_process
    end

    context "when a request fails" do
      it "logs failure events" do
        allow(excon_double).to receive(:request).and_raise(Excon::Error::Socket.new(Exception.new("fail")))

        expect { connection.request(method: :get, path: "/fail") }.to raise_error(DockerSwarm::Error::Communication)

        expect(logged.find { |_, msg| msg[:event] == "request_failure" }&.first).to eq("ERROR")
      end

      it "unwraps DockerSwarm errors" do
        # Simulamos un error de DockerSwarm envuelto por Excon
        ds_error = DockerSwarm::Error::Conflict.new("already exists")
        excon_error = Excon::Error::Socket.new(ds_error)

        # Inyectamos la causa manualmente si es necesario (en tests a veces no se propaga igual)
        allow(excon_error).to receive(:cause).and_return(ds_error)
        allow(excon_double).to receive(:request).and_raise(excon_error)

        expect { connection.request(method: :get, path: "/fail") }.to raise_error(DockerSwarm::Error::Conflict)

        expect(event("request_failure"))
          .to include("exception.type": "DockerSwarm::Error::Conflict", "exception.message": "already exists")
        expect(event("request_failure")).not_to include(:error, :message)
      end
    end
  end
end
