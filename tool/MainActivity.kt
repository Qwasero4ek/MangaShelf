package tdv.template

import android.app.Activity
import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
private val requestBackup = 7301
private var pending: MethodChannel.Result? = null
private var source: File? = null

override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
super.configureFlutterEngine(flutterEngine)

MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tdv/backup")
.setMethodCallHandler { call, result ->
if (call.method != "saveBackup") {
result.notImplemented()
return@setMethodCallHandler
}

if (pending != null) {
result.error("BUSY", "Резервная копия уже сохраняется", null)
return@setMethodCallHandler
}

val file = call.argument<String>("sourcePath")?.let { File(it) }
if (file == null || !file.isFile) {
result.error("NO_FILE", "Файл резервной копии не найден", null)
return@setMethodCallHandler
}

source = file
pending = result

val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
addCategory(Intent.CATEGORY_OPENABLE)
type = call.argument<String>("mimeType") ?: "application/octet-stream"
putExtra(
Intent.EXTRA_TITLE,
call.argument<String>("fileName") ?: "MangaShelf-backup.library"
)
}

try {
startActivityForResult(intent, requestBackup)
} catch (e: Exception) {
pending = null
source = null
result.error("PICKER_FAILED", e.message, null)
}
}
}

override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
super.onActivityResult(requestCode, resultCode, data)
if (requestCode != requestBackup) return

val result = pending ?: return
val file = source
val uri = data?.data

if (resultCode != Activity.RESULT_OK || uri == null || file == null) {
pending = null
source = null
result.success(false)
return
}

Thread {
try {
val output = contentResolver.openOutputStream(uri, "wt")
?: throw IllegalStateException("Не удалось открыть файл для записи")

output.use { out ->
file.inputStream().use { input ->
input.copyTo(out, 256 * 1024)
}
}

runOnUiThread {
pending = null
source = null
result.success(true)
}
} catch (e: Exception) {
runOnUiThread {
pending = null
source = null
result.error(
"COPY_FAILED",
"Копия не сохранена; выбранный файл может быть неполным. ${e.message}",
null
)
}
}
}.start()
}
}
