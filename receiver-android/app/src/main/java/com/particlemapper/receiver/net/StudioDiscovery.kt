package com.particlemapper.receiver.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.util.Log
import com.particlemapper.receiver.proto.SERVICE_TYPE
import java.util.ArrayDeque

/**
 * Finds ParticleMapper Studio with DNS-SD (`_pmstudio._tcp`) via NsdManager. Keeps a table of
 * resolved studios; [pick] chooses one, preferring studios this receiver has paired with.
 */
class StudioDiscovery(context: Context) {
    data class Studio(val serviceName: String, val host: String, val port: Int, val studioId: String, val name: String)

    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private var multicastLock: WifiManager.MulticastLock? = null
    private val found = LinkedHashMap<String, Studio>()
    private val toResolve = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var listener: NsdManager.DiscoveryListener? = null

    @Synchronized fun start() {
        if (listener != null) return
        // Some TV Wi-Fi drivers filter multicast unless a lock is held.
        multicastLock = wifi.createMulticastLock("pm-discovery").apply { setReferenceCounted(false); acquire() }
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) { Log.i(TAG, "discovery started") }
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) { Log.w(TAG, "discovery failed $errorCode") }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) = enqueueResolve(info)
            override fun onServiceLost(info: NsdServiceInfo) {
                synchronized(this@StudioDiscovery) { found.remove(info.serviceName) }
            }
        }
        listener = l
        try {
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l)
        } catch (e: Exception) {
            Log.w(TAG, "discoverServices: $e")
            listener = null
        }
    }

    @Synchronized fun stop() {
        listener?.let { try { nsd.stopServiceDiscovery(it) } catch (_: Exception) {} }
        listener = null
        multicastLock?.let { if (it.isHeld) it.release() }
        multicastLock = null
        found.clear(); toResolve.clear(); resolving = false
    }

    @Synchronized fun pick(paired: List<String>, preferred: String): Studio? {
        val all = found.values.toList()
        return all.firstOrNull { it.studioId == preferred && preferred.isNotEmpty() }
            ?: all.firstOrNull { it.studioId in paired }
            ?: all.firstOrNull()
    }

    @Synchronized private fun enqueueResolve(info: NsdServiceInfo) {
        toResolve.add(info)
        resolveNext()
    }

    // NsdManager.resolveService handles one request at a time on older Android versions.
    @Suppress("DEPRECATION")
    @Synchronized private fun resolveNext() {
        if (resolving) return
        val info = toResolve.poll() ?: return
        resolving = true
        try {
            nsd.resolveService(info, object : NsdManager.ResolveListener {
                override fun onResolveFailed(si: NsdServiceInfo, errorCode: Int) {
                    Log.w(TAG, "resolve ${si.serviceName} failed $errorCode")
                    done()
                }

                override fun onServiceResolved(si: NsdServiceInfo) {
                    val host = si.host?.hostAddress
                    if (host != null) {
                        val attrs = si.attributes
                        val id = attrs["id"]?.toString(Charsets.UTF_8) ?: ""
                        val name = attrs["name"]?.toString(Charsets.UTF_8) ?: si.serviceName
                        synchronized(this@StudioDiscovery) {
                            found[si.serviceName] = Studio(si.serviceName, host, si.port, id, name)
                        }
                        Log.i(TAG, "studio '$name' at $host:${si.port}")
                    }
                    done()
                }

                private fun done() {
                    synchronized(this@StudioDiscovery) { resolving = false; resolveNext() }
                }
            })
        } catch (e: Exception) {
            Log.w(TAG, "resolveService: $e")
            resolving = false
        }
    }

    companion object { private const val TAG = "PMDiscovery" }
}
