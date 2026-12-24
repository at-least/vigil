package vigil.sdk;

import static org.junit.Assert.assertNull;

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
        vigil.operation(none, attributes).end(new Vigil.Outcome.Failed(none));
        vigil.operation(none, null).end(Vigil.Outcome.Ok.INSTANCE);
    }
}
