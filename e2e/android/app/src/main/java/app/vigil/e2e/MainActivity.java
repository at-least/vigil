package app.vigil.e2e;

import android.app.Activity;
import android.content.Context;
import android.content.ContextWrapper;
import android.os.Bundle;
import vigil.sdk.Vigil;

// Launched by the test: `-e vigil <url>` and `-e key <ingest key>` always,
// `-e crash jvm|native` to die, `-e lines yes` to send the lines on the device. A
// launch without crash logs an error inside an operation that fails, ends another
// well, and sends Android's records of the launches that died.
public final class MainActivity extends Activity {
    static {
        System.loadLibrary("crasher");
    }

    private static native void crashNative();

    // Which kind of a failure an operation of the app ends with.
    private enum Failure implements Vigil.Word {
        OFFLINE("offline");

        private final String word;

        Failure(String word) {
            this.word = word;
        }

        @Override
        public String getWord() {
            return word;
        }
    }

    // Whether an activity of this process has done the launch's work.
    private static boolean launched;

    // A start that throws, here for a Context with no ActivityManager, begins nothing: the
    // start after it is the launch's first, and the test counts one launch of the two.
    private void startThatThrows(String url, String key) {
        Context without = new ContextWrapper(getApplicationContext()) {
            @Override
            public Object getSystemService(String name) {
                return ACTIVITY_SERVICE.equals(name) ? null : super.getSystemService(name);
            }
        };
        try {
            Vigil.INSTANCE.start(without, url, key);
        } catch (IllegalStateException e) {
            return;
        }
        throw new AssertionError("Vigil.start took a Context with no ActivityManager");
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        // Android makes the activity anew in the same process when its configuration changes: the
        // SDK runs already, and what the launch was for is done
        if (launched) {
            return;
        }
        launched = true;
        String url = getIntent().getStringExtra("vigil");
        String key = getIntent().getStringExtra("key");
        startThatThrows(url, key);
        Vigil.INSTANCE.start(getApplicationContext(), url, key);
        String crash = getIntent().getStringExtra("crash");
        Vigil.INSTANCE.log(Vigil.Severity.INFO, "e2e launched crash=" + crash);
        if ("jvm".equals(crash)) {
            CartLoader.load(null);
        } else if (crash == null) {
            Vigil.Operation saving = Vigil.INSTANCE.operation("e2e.save");
            CartSaver.save(null);
            saving.end(new Vigil.Outcome.Failed(Failure.OFFLINE));
            Vigil.INSTANCE.operation("e2e.open").end();
            if (getIntent().getStringExtra("lines") != null) {
                Vigil.INSTANCE.sendLines();
            }
        } else if ("native".equals(crash)) {
            // The activity manager starts the process of a top activity that died unresumed
            // again, with this intent, when it hears of the death before debuggerd's report of
            // the crash: a launch and a crash the test did not make. It starts none for an
            // activity that is finishing, which it is once finish() returns.
            finish();
            crashNative();
        }
    }
}
