package io.allincode;

import io.smallrye.mutiny.Uni;
import jakarta.inject.Inject;
import jakarta.ws.rs.GET;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.Produces;
import jakarta.ws.rs.QueryParam;
import jakarta.ws.rs.core.MediaType;
import jakarta.ws.rs.core.Response;

@Path("/rate-limit")
public class RateLimiterResource {

    @Inject
    RateLimiter rateLimiter;

    @GET
    @Produces(MediaType.APPLICATION_JSON)
    public Uni<Response> check(@QueryParam("userId") String userId) {
        if (userId == null || userId.isBlank()) {
            return Uni.createFrom().item(
                    Response.status(Response.Status.BAD_REQUEST)
                            .entity("{\"error\":\"userId is required\"}")
                            .build());
        }

        return rateLimiter.allowRequest(userId)
                .map(allowed -> allowed
                        ? Response.ok("{\"allowed\":true}").build()
                        : Response.status(429)
                                .entity("{\"allowed\":false,\"message\":\"Rate limit exceeded\"}")
                                .build());
    }
}
