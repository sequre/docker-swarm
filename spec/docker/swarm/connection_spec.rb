# frozen_string_literal: true

require "spec_helper"

RSpec.describe DockerSwarm::Connection do
  let(:logger) { instance_double(Logger, level: Logger::INFO) }
  let(:socket_path) { "unix:///var/run/docker.sock" }
  let(:connection) { described_class.new(socket_path, logger) }
  let(:excon_double) { instance_double(Excon::Connection) }
  let(:response_double) { instance_double(Excon::Response, status: 200, body: "{}") }

  before do
    allow(Excon).to receive(:new).and_return(excon_double)
    allow(excon_double).to receive(:request).and_return(response_double)
    allow(logger).to receive(:info)
    allow(logger).to receive(:error)
    allow(logger).to receive(:debug)
  end

  describe "#request" do
    it "loguea el éxito como un Hash" do
      expect(logger).to receive(:info)
        .with(hash_including(component: "docker_swarm.connection", event: "request_success", source: "http"))
      connection.request(method: :get, path: "/info")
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
      expect(logger).to receive(:info).with(hash_including(password: "secret123"))
      connection.request(method: :post, path: "/auth", password: "secret123")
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
      expect(logger).to receive(:info).with(hash_including(headers: { "X-Registry-Auth" => "opaque-cred" }))
      connection.request(method: :post, path: "/services/create",
                         headers: { "X-Registry-Auth" => "opaque-cred" })
    end

    it "le pasa X-Registry-Auth al logger en el log de fallo" do
      allow(excon_double).to receive(:request).and_raise(Excon::Error::Socket.new(Exception.new("fail")))
      expect(logger).to receive(:error).with(hash_including(headers: { "X-Registry-Auth" => "opaque-cred" }))
      expect do
        connection.request(method: :post, path: "/services/create",
                           headers: { "X-Registry-Auth" => "opaque-cred" })
      end.to raise_error(DockerSwarm::Error::Communication)
    end

    it "includes duration_s in logs" do
      expect(logger).to receive(:info).with(hash_including(duration_s: kind_of(Numeric)))
      connection.request(method: :get, path: "/info")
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
      expect(logger).to receive(:info) do |payload|
        expect(payload).to include(request_body: { "Name" => "db", "Data" => "c2VjcmV0" })
        expect(payload).not_to have_key(:body)
      end
      connection.request(method: :post, path: "/secrets/create", body: { "Name" => "db", "Data" => "c2VjcmV0" })
    end

    it "no arma el log de debug si el nivel no lo pide" do
      expect(logger).not_to receive(:debug)
      connection.request(method: :get, path: "/info")
    end

    # Lo que recibe el logger se verifica afuera del stub: adentro, un error lo atraparía el rescue de log_event.
    it "arma el log de debug en bloque cuando el nivel lo pide" do
      allow(logger).to receive(:level).and_return(Logger::DEBUG)
      received = nil
      allow(logger).to receive(:debug) { |*args, &block| received = { args: args, block: block } }

      connection.request(method: :get, path: "/info")

      expect(received[:args]).to be_empty
      expect(received[:block].call).to include(event: "request_started", path: "/info")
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

        expect(logger).to receive(:error).with(hash_including(event: "request_failure"))
        expect { connection.request(method: :get, path: "/fail") }.to raise_error(DockerSwarm::Error::Communication)
      end

      it "unwraps DockerSwarm errors" do
        # Simulamos un error de DockerSwarm envuelto por Excon
        ds_error = DockerSwarm::Error::Conflict.new("already exists")
        excon_error = Excon::Error::Socket.new(ds_error)

        # Inyectamos la causa manualmente si es necesario (en tests a veces no se propaga igual)
        allow(excon_error).to receive(:cause).and_return(ds_error)
        allow(excon_double).to receive(:request).and_raise(excon_error)

        expect(logger).to receive(:error) do |payload|
          expect(payload).to include("exception.type": "DockerSwarm::Error::Conflict", "exception.message": "already exists")
          expect(payload).not_to include(:error, :message)
        end
        expect { connection.request(method: :get, path: "/fail") }.to raise_error(DockerSwarm::Error::Conflict)
      end
    end
  end
end
