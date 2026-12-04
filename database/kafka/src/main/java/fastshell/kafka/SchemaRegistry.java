package fastshell.kafka;

import java.io.IOException;
import java.io.InputStream;
import java.net.ProxySelector;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;

import fastshell.kafka.Protocol.Failure;
import fastshell.kafka.Protocol.Reply;
import fastshell.kafka.Protocol.Request;

import static fastshell.kafka.Protocol.MIB;
import static fastshell.kafka.Protocol.number;
import static fastshell.kafka.Protocol.text;

/** Fetches a bounded schema response without forwarding Kafka credentials. */
final class SchemaRegistry {
    private SchemaRegistry() { }

    static void read(Request request, Reply reply, Deadline deadline) throws Exception {
        long id = number(request.arg(0, 10), 0, Integer.MAX_VALUE);
        URI endpoint = schemaEndpoint(request.field(7, 4_096), id);
        try (HttpClient client = HttpClient.newBuilder().connectTimeout(deadline.duration(3_000))
                .followRedirects(HttpClient.Redirect.NEVER).proxy(ProxySelector.of(null)).build()) {
            HttpRequest query = HttpRequest.newBuilder(endpoint).GET().timeout(deadline.duration(5_000))
                    .header("Accept", "application/vnd.schemaregistry.v1+json, application/json").build();
            HttpResponse<InputStream> response = client.send(query, HttpResponse.BodyHandlers.ofInputStream());
            try (InputStream body = response.body()) {
                if (response.statusCode() == 404) throw new Failure("REGISTRY_NOT_FOUND");
                if (response.statusCode() != 200) throw new Failure("REGISTRY_FAILED");
                byte[] raw = body.readNBytes(MIB + 1);
                if (raw.length > MIB) throw new Failure("LIMIT_EXCEEDED");
                String json;
                try {
                    json = text(raw).strip();
                } catch (Failure invalidEncoding) {
                    throw new Failure("REGISTRY_FAILED");
                }
                if (!json.startsWith("{") || !json.endsWith("}")) throw new Failure("REGISTRY_FAILED");
                if (!reply.tryRow("schema", raw)) throw new Failure("LIMIT_EXCEEDED");
            }
        } catch (IOException failure) {
            throw new Failure(failure instanceof java.net.http.HttpTimeoutException ? "TIMEOUT" : "REGISTRY_FAILED");
        }
    }

    private static URI schemaEndpoint(String input, long id) throws Failure {
        try {
            URI uri = URI.create(input);
            String host = uri.getHost();
            boolean https = "https".equalsIgnoreCase(uri.getScheme());
            boolean loopback = "http".equalsIgnoreCase(uri.getScheme()) && ("127.0.0.1".equals(host) || "[::1]".equals(host));
            if (host == null || (!https && !loopback) || uri.getRawUserInfo() != null || uri.getRawQuery() != null
                    || uri.getRawFragment() != null || uri.getPort() == 0 || uri.getPort() > 65535) {
                throw new Failure("REGISTRY_INVALID_URL");
            }
            String base = uri.toASCIIString();
            if (base.endsWith("/")) base = base.substring(0, base.length() - 1);
            return URI.create(base + "/schemas/ids/" + id);
        } catch (IllegalArgumentException invalid) {
            throw new Failure("REGISTRY_INVALID_URL");
        }
    }
}
