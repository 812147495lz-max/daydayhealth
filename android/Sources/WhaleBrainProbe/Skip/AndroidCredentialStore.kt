package whale.brain.probe

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal object AndroidCredentialStore {
    private const val storeName = "AndroidKeyStore"
    private const val keyAlias = "WhaleBrainCompanion.credentials.v1"
    private const val preferencesName = "whalebrain_encrypted_credentials"
    private const val transformation = "AES/GCM/NoPadding"
    private const val nonceSize = 12
    private const val tagBits = 128

    @Synchronized
    fun save(context: Context, account: String, value: ByteArray) {
        val keyStore = openKeyStore()
        val key = getKey(keyStore) ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, storeName)
            .apply {
                init(
                    KeyGenParameterSpec.Builder(
                        keyAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
                    )
                        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .setKeySize(256)
                        .build()
                )
            }
            .generateKey()
        val cipher = Cipher.getInstance(transformation)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.updateAAD(account.toByteArray(Charsets.UTF_8))
        check(cipher.iv.size == nonceSize)
        val encrypted = Base64.encodeToString(cipher.iv + cipher.doFinal(value), Base64.NO_WRAP)
        check(preferences(context).edit().putString(account, encrypted).commit()) {
            "无法保存安全凭据。"
        }
    }

    @Synchronized
    fun load(context: Context, account: String): ByteArray? {
        val encrypted = preferences(context).getString(account, null) ?: return null
        return try {
            val payload = Base64.decode(encrypted, Base64.NO_WRAP)
            if (payload.size < nonceSize + tagBits / 8) return null
            val key = getKey(openKeyStore()) ?: return null
            val cipher = Cipher.getInstance(transformation)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(tagBits, payload, 0, nonceSize))
            cipher.updateAAD(account.toByteArray(Charsets.UTF_8))
            cipher.doFinal(payload, nonceSize, payload.size - nonceSize)
        } catch (_: GeneralSecurityException) {
            null
        } catch (_: IOException) {
            null
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    @Synchronized
    fun clear(context: Context, account: String) {
        check(preferences(context).edit().remove(account).commit()) {
            "无法清除安全凭据。"
        }
    }

    private fun preferences(context: Context) =
        context.getSharedPreferences(preferencesName, Context.MODE_PRIVATE)

    private fun openKeyStore(): KeyStore = KeyStore.getInstance(storeName).apply { load(null) }

    private fun getKey(keyStore: KeyStore): SecretKey? = keyStore.getKey(keyAlias, null) as? SecretKey
}
