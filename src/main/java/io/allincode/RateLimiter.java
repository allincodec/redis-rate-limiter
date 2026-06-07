package io.allincode;

import io.smallrye.mutiny.Uni;

public interface RateLimiter {

    Uni<Boolean> allowRequest(String userId);
}
