package io.allincode;

import io.quarkus.redis.datasource.ReactiveRedisDataSource;
import io.smallrye.mutiny.Uni;
import io.vertx.mutiny.redis.client.Command;
import io.vertx.mutiny.redis.client.Redis;
import io.vertx.mutiny.redis.client.Request;
import jakarta.annotation.PostConstruct;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.inject.Inject;
import org.eclipse.microprofile.config.inject.ConfigProperty;

import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.time.Instant;

@ApplicationScoped
public class SlidingWindow implements RateLimiter {

    @Inject
    ReactiveRedisDataSource dataSource;

    @ConfigProperty(name = "rate-limiter.window-ms", defaultValue = "10000")
    long windowMs;

    @ConfigProperty(name = "rate-limiter.max-requests", defaultValue = "100")
    long maxRequests;

    private Redis redis;
    private String script;

    @PostConstruct
    void init() {
        redis = dataSource.getRedis();
        try (InputStream is = getClass().getClassLoader().getResourceAsStream("sliding_window.lua")) {
            script = new String(is.readAllBytes(), StandardCharsets.UTF_8);
        } catch (Exception e) {
            throw new RuntimeException("Failed to load sliding_window.lua", e);
        }
    }

    @Override
    public Uni<Boolean> allowRequest(String userId) {
        String key   = "requests:" + userId;
        long now     = Instant.now().toEpochMilli();
        long cutoff  = now - windowMs;
        long ttlMs   = windowMs * 2;

        return redis.send(
                Request.cmd(Command.EVAL)
                        .arg(script)
                        .arg(1)                          // numkeys — cluster uses this to find KEYS[1]
                        .arg(key)                        // KEYS[1]
                        .arg(String.valueOf(now))        // ARGV[1]
                        .arg(String.valueOf(cutoff))     // ARGV[2]
                        .arg(String.valueOf(maxRequests))// ARGV[3]
                        .arg(String.valueOf(ttlMs))      // ARGV[4]
        ).map(r -> r.toLong() == 1L);
    }
}
