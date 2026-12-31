package com.ryanheise.just_audio;

import android.content.Context;
import androidx.annotation.NonNull;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel.MethodCallHandler;
import io.flutter.plugin.common.MethodChannel.Result;
import java.util.HashMap;
import java.util.List;
import java.util.ArrayList;
import java.util.Map;

public class MainMethodCallHandler implements MethodCallHandler {

    private final Context applicationContext;
    private final BinaryMessenger messenger;

    private boolean offloadAllowed;
    boolean platformControl;
    volatile String decoded = "platform";
    volatile long deadlineUs;
    int underruns;
    private String nextMeter;
    String takeMeter() {
        String id = nextMeter;
        nextMeter = null;
        return id;
    }
    private final Map<String, AudioPlayer> players = new HashMap<>();

    public MainMethodCallHandler(Context applicationContext,
            BinaryMessenger messenger) {
        this.applicationContext = applicationContext;
        this.messenger = messenger;
    }

    @Override
    public void onMethodCall(MethodCall call, @NonNull Result result) {
        switch (call.method) {
        case "pearProbeRoute":
            if (applicationContext.getPackageName().equals("com.peerm.peerm_app.probe")) {
                result.success(decoded + " deadlineUs=" + deadlineUs + " underruns=" + underruns);
            } else {
                result.notImplemented();
            }
            break;
        case "pearLabMp3":
            if (!applicationContext.getPackageName().equals("com.peerm.peerm_app.probe")) {
                result.notImplemented();
                break;
            }
            platformControl = Boolean.FALSE.equals(call.arguments);
            result.success(null);
            break;
        case "pearPrepareMeter":
            nextMeter = (String) call.arguments;
            result.success(null);
            break;
        case "pearSetOffloadAllowed": {
            offloadAllowed = Boolean.TRUE.equals(call.arguments);
            for (AudioPlayer player : players.values()) {
                player.setOffloadAllowed(offloadAllowed);
            }
            result.success(null);
            break;
        }
        case "init": {
            String id = call.argument("id");
            if (players.containsKey(id)) {
                result.error("Platform player " + id + " already exists", null, null);
                break;
            }
            List<Object> rawAudioEffects = call.argument("androidAudioEffects");
            players.put(
                id,
                new AudioPlayer(
                    this,
                    applicationContext,
                    messenger,
                    id,
                    call.argument("audioLoadConfiguration"),
                    rawAudioEffects,
                    call.argument("androidAudioOffloadPreferences"),
                    call.argument("androidOffloadSchedulingEnabled"),
		    call.argument("useLazyPreparation")
                )
            );
            players.get(id).setOffloadAllowed(offloadAllowed);
            result.success(null);
            break;
        }
        case "disposePlayer": {
            String id = call.argument("id");
            AudioPlayer player = players.get(id);
            if (player != null) {
                player.dispose();
                players.remove(id);
            }
            result.success(new HashMap<String, Object>());
            break;
        }
        case "disposeAllPlayers": {
            dispose();
            result.success(new HashMap<String, Object>());
            break;
        }
        default:
            result.notImplemented();
            break;
        }
    }

    void dispose() {
        for (AudioPlayer player : new ArrayList<AudioPlayer>(players.values())) {
            player.dispose();
        }
        players.clear();
    }
}
