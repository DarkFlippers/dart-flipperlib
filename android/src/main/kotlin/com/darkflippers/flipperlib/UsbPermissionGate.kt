package com.darkflippers.flipperlib

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Gets USB permission for a serial Flipper before usb_serial opens it, and
 * answers as soon as the app holds that permission, whichever dialog gave it.
 *
 * usb_serial asks for permission itself and finishes only when the reply to
 * its own request arrives. But an app whose manifest filters
 * `USB_DEVICE_ATTACHED` also gets Android's `Open <app>?` dialog when the
 * cable goes in, and confirming that one grants the same permission without
 * answering usb_serial's request. With the app already running, the open then
 * either waited out the session's deadline or read the torn-down request as a
 * refusal, and the cable did nothing.
 *
 * So the wait here ends on [UsbManager.hasPermission], polled, as well as on
 * the reply. A reply that says no is checked against [UsbManager.hasPermission]
 * for [DENIED_GRACE_MS] before it is believed, for the same reason.
 *
 * Answers, as a string: `granted`, `denied`, `unanswered` (nothing within the
 * caller's timeout) or `gone` (the device is not on the bus, or there is no
 * USB service). A second caller for the same device joins the wait already
 * running and gets its answer, deadline included. A request Android refuses
 * outright is a `request_failed` error. Everything runs on the main thread:
 * channel calls, broadcasts and the poll.
 */
internal class UsbPermissionGate(messenger: BinaryMessenger, private val context: Context) :
    MethodChannel.MethodCallHandler {
    companion object {
        private const val CHANNEL = "flipperlib/usb"
        private const val ACTION = "com.darkflippers.flipperlib.USB_SERIAL_PERMISSION"
        private const val POLL_MS = 250L
        private const val DENIED_GRACE_MS = 1000L
    }

    private val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager
    private val channel = MethodChannel(messenger, CHANNEL).also { it.setMethodCallHandler(this) }
    private val handler = Handler(Looper.getMainLooper())

    /** One wait per device name; a second caller joins it rather than asking twice. */
    private val waits = mutableMapOf<String, Wait>()

    private inner class Wait(val name: String, var deadline: Long) : Runnable {
        val results = mutableListOf<MethodChannel.Result>()

        /** A reply said no. The deadline is then [DENIED_GRACE_MS] away at most. */
        var denied = false

        override fun run() {
            val usb = manager
            val device = usb?.deviceList?.get(name)
            when {
                usb == null || device == null -> finish("gone")
                usb.hasPermission(device) -> finish("granted")
                SystemClock.elapsedRealtime() >= deadline -> finish(if (denied) "denied" else "unanswered")
                else -> handler.postDelayed(this, POLL_MS)
            }
        }

        fun finish(answer: String) {
            handler.removeCallbacks(this)
            waits.remove(name)
            results.forEach { it.success(answer) }
        }
    }

    private val replyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action != ACTION) return
            val device = intent.usbDeviceExtra() ?: return
            val wait = waits[device.deviceName] ?: return
            if (intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)) {
                wait.finish("granted")
                return
            }
            // Not believed yet: see the class doc. The poll, which is always
            // pending while the wait is registered, answers it.
            wait.denied = true
            wait.deadline = minOf(wait.deadline, SystemClock.elapsedRealtime() + DENIED_GRACE_MS)
        }
    }

    init {
        val filter = IntentFilter(ACTION)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            // The reply is addressed to this package, so it stays private.
            context.registerReceiver(replyReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(replyReceiver, filter)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ensurePermission" -> {
                val name = call.argument<String>("deviceName")
                val timeoutMs = call.argument<Number>("timeoutMs")?.toLong()
                if (name == null || timeoutMs == null) {
                    result.error("bad_args", "deviceName and timeoutMs are required", null)
                    return
                }
                ensure(name, timeoutMs, result)
            }
            else -> result.notImplemented()
        }
    }

    private fun ensure(name: String, timeoutMs: Long, result: MethodChannel.Result) {
        val usb = manager
        val device = usb?.deviceList?.get(name)
        if (usb == null || device == null) {
            result.success("gone")
            return
        }
        if (usb.hasPermission(device)) {
            result.success("granted")
            return
        }
        waits[name]?.let {
            it.results.add(result)
            return
        }
        val intent = Intent(ACTION).setPackage(context.packageName)
        // Mutable because the system fills in the device and the answer.
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        // Asked before the wait is registered: a wait left behind by a request
        // that threw would hold an answered result, and every later caller
        // for the device would join it and never hear back.
        try {
            usb.requestPermission(device, PendingIntent.getBroadcast(context, device.deviceId, intent, flags))
        } catch (e: RuntimeException) {
            result.error("request_failed", e.toString(), null)
            return
        }
        val wait = Wait(name, SystemClock.elapsedRealtime() + timeoutMs)
        wait.results.add(result)
        waits[name] = wait
        handler.postDelayed(wait, POLL_MS)
    }

    fun dispose() {
        for (wait in waits.values.toList()) {
            handler.removeCallbacks(wait)
            wait.results.forEach { it.error("detached", "Plugin detached from the engine", null) }
        }
        waits.clear()
        channel.setMethodCallHandler(null)
        try {
            context.unregisterReceiver(replyReceiver)
        } catch (_: IllegalArgumentException) {
            // Not registered: nothing to undo.
        }
    }
}
