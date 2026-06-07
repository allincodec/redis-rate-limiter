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
public class TokenBucket {

    @Inject
    ReactiveRedisDataSource dataSource;

    @ConfigProperty(name = "rate-limiter.token-bucket.capacity", defaultValue = "100")
    long capacity;

    @ConfigProperty(name = "rate-limiter.token-bucket.refill-rate", defaultValue = "10")
    double refillRatePerSec;

    private Redis redis;
    private String script;

    @PostConstruct
    void init() {
        redis = dataSource.getRedis();
        try (InputStream is = getClass().getClassLoader().getResourceAsStream("token_bucket.lua")) {
            script = new String(is.readAllBytes(), StandardCharsets.UTF_8);
        } catch (Exception e) {
            throw new RuntimeException("Failed to load token_bucket.lua", e);
        }
    }

    public Uni<Boolean> allowRequest(String userId) {
        String key  = "tb:" + userId;
        long now    = Instant.now().toEpochMilli();
        long ttlMs  = (long) ((capacity / refillRatePerSec) * 1000 * 2);

        return redis.send(
                Request.cmd(Command.EVAL)
                        .arg(script)
                        .arg(1)                              // numkeys
                        .arg(key)                            // KEYS[1]
                        .arg(String.valueOf(now))            // ARGV[1]
                        .arg(String.valueOf(capacity))       // ARGV[2]
                        .arg(String.valueOf(refillRatePerSec))// ARGV[3]
                        .arg(String.valueOf(ttlMs))          // ARGV[4]
        ).map(r -> r.toLong() == 1L);
    }
}
