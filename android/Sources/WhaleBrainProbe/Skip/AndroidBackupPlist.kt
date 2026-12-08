package whale.brain.probe

import com.dd.plist.BinaryPropertyListParser
import com.dd.plist.BinaryPropertyListWriter
import com.dd.plist.NSArray
import com.dd.plist.NSData
import com.dd.plist.NSDate
import com.dd.plist.NSDictionary
import com.dd.plist.NSNumber
import com.dd.plist.NSObject
import com.dd.plist.NSString
import org.json.JSONArray
import skip.foundation.Data
import skip.foundation.Date
import skip.foundation.UserDefaults
import skip.lib.Array
import skip.lib.Dictionary

internal object AndroidBackupPlist {
    private const val favoriteKey = "wbFavoriteHealthMetrics"

    data class Archive(
        val version: Int,
        val account: String,
        val preferences: Dictionary<String, Data>,
        val files: Dictionary<String, Data>,
        val healthQueue: Data?,
        val legacyHealthState: Dictionary<String, Data>?
    )

    fun encode(
        version: Int, account: String, preferences: Dictionary<String, Data>,
        files: Dictionary<String, Data>, healthQueue: Data?,
        legacyHealthState: Dictionary<String, Data>?
    ): Data {
        val root = NSDictionary()
        root["version"] = NSNumber(version)
        root["account"] = NSString(account)
        root["preferences"] = encodeDataDictionary(preferences)
        root["files"] = encodeDataDictionary(files)
        healthQueue?.let { root["healthQueue"] = NSData(it.platformValue) }
        legacyHealthState?.let { root["legacyHealthState"] = encodeDataDictionary(it) }
        return Data(platformValue = BinaryPropertyListWriter.writeToArray(root))
    }

    fun decode(data: Data): Archive {
        val root = parseDictionary(data)
        val version = root["version"] as? NSNumber
        require(version != null && version.isInteger && version.longValue() in 0..Int.MAX_VALUE.toLong())
        return Archive(
            version.intValue(),
            (root["account"] as NSString).content,
            decodeDataDictionary(root["preferences"]),
            decodeDataDictionary(root["files"]),
            root["healthQueue"]?.let { decodeData(it) },
            root["legacyHealthState"]?.let { decodeDataDictionary(it) }
        )
    }

    fun encodePreference(key: String, value: Any): Data {
        val root = NSDictionary()
        root["value"] = if (key == favoriteKey) {
            val favorites = parseFavorites(value as String)
            NSArray(*favorites.map { NSString(it) }.toTypedArray())
        } else {
            when (value) {
                is String -> NSString(value)
                is Boolean -> NSNumber(value)
                is Byte, is Short, is Int, is Long -> NSNumber((value as Number).toLong())
                is Float, is Double -> NSNumber((value as Number).toDouble())
                is Data -> NSData(value.platformValue)
                is Date -> NSDate(value.kotlin())
                else -> throw IllegalArgumentException("备份中的设置类型无法保存。")
            }
        }
        return Data(platformValue = BinaryPropertyListWriter.writeToArray(root))
    }

    fun decodePreference(key: String, data: Data): Any {
        val value = parseDictionary(data)["value"]
        if (key == favoriteKey) {
            val favorites = requireNotNull(value as? NSArray) { "备份中的收藏列表无法读取。" }
            return JSONArray(favorites.array.map { (it as NSString).content }).toString()
        }
        return when (value) {
            is NSString -> value.content
            is NSNumber -> when {
                value.isBoolean -> value.boolValue()
                value.isInteger -> value.longValue()
                else -> value.doubleValue()
            }
            is NSData -> decodeData(value)
            is NSDate -> Date(platformValue = value.date)
            else -> throw IllegalArgumentException("备份中的设置无法读取。")
        }
    }

    fun storeFavorites(values: Array<String>) {
        UserDefaults.standard.set(JSONArray(values.kotlin()).toString(), forKey = favoriteKey)
    }

    fun loadFavorites(): Array<String>? =
        UserDefaults.standard.string(forKey = favoriteKey)?.let { Array(parseFavorites(it)) }

    private fun parseFavorites(value: String): List<String> {
        val list = JSONArray(value)
        return List(list.length()) { list.getString(it) }
    }

    private fun parseDictionary(data: Data): NSDictionary =
        BinaryPropertyListParser.parse(data.platformValue) as NSDictionary

    private fun encodeDataDictionary(values: Dictionary<String, Data>): NSDictionary {
        val dictionary = NSDictionary()
        for (entry in values.iterable) {
            dictionary[entry.element0] = NSData(entry.element1.platformValue)
        }
        return dictionary
    }

    private fun decodeDataDictionary(value: NSObject?): Dictionary<String, Data> =
        Dictionary(map = (value as NSDictionary).entries.associate { it.key to decodeData(it.value) })

    private fun decodeData(value: NSObject): Data = Data(platformValue = (value as NSData).bytes())
}
