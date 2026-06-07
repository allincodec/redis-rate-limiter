package io.allincode;

public interface RateLimiter {
    boolean allowRequest(String userId);
}
