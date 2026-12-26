package vigil.sdk;

import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import java.io.IOException;
import java.util.HashMap;
import java.util.Map;
import org.junit.Test;

/** The calls an app written in Java makes, whose compiler lets a null pass where Kotlin's lets none. */
public class JavaCallerTest {
    /** An exception with no message, logged in the app's own catch block, ends no app. */
    @Test
    public void aNullTextThrowsNothing() {
        String none = new IOException().getMessage();
        assertNull(none);
        Map<String, String> attributes = new HashMap<>();
        attributes.put("reason", none);
        attributes.put(none, "a value");
        Vigil vigil = Vigil.INSTANCE;
        vigil.log(Vigil.Severity.ERROR, none);
        vigil.log(Vigil.Severity.ERROR, none, attributes);
        vigil.log(Vigil.Severity.ERROR, none, null);
        vigil.operation(none).end();
        vigil.operation(none).end(new Vigil.Outcome.Refused(() -> none));
    }

    /** Each call as Java writes it, a constant of an enum of the app's for a word. */
    @Test
    public void eachCallIsMadeFromJava() {
        Vigil vigil = Vigil.INSTANCE;
        assertTrue(vigil.operation("checkout").getTraceparent().endsWith("-01"));
        vigil.operation("checkout").end();
        vigil.operation("checkout").end(new Vigil.Outcome.Ok());
        vigil.operation("checkout").end(new Vigil.Outcome.Ok(Cart.EMPTY));
        vigil.operation("checkout").end(new Vigil.Outcome.Refused(Cart.EMPTY));
        vigil.operation("checkout").end(new Vigil.Outcome.Failed(Cart.EMPTY));
        vigil.sendLines();
    }

    private enum Cart implements Vigil.Word {
        EMPTY("empty");

        private final String word;

        Cart(String word) {
            this.word = word;
        }

        @Override
        public String getWord() {
            return word;
        }
    }
}
