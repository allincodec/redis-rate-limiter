package io.allincode;

import io.quarkus.test.junit.QuarkusTest;
import org.junit.jupiter.api.Test;

import static io.restassured.RestAssured.given;
import static org.hamcrest.CoreMatchers.notNullValue;

@QuarkusTest
public class AppTest {

    @Test
    void rateLimitEndpointRequiresUserId() {
        given()
            .when().get("/rate-limit")
            .then()
            .statusCode(400);
    }

    @Test
    void rateLimitEndpointReturnsAllowedField() {
        given()
            .queryParam("userId", "test-user")
            .when().get("/rate-limit")
            .then()
            .statusCode(200)
            .body("allowed", notNullValue());
    }
}
