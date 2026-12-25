"""A second copy of the REAL OBS with throwaway settings, for tests that stream only to this Mac.
The OBS you have open, its settings and its stream key are never touched, and no camera or microphone is opened. Set RIG_PORT and RIG_OBS first."""
import os
import glob, signal
from rig import *
WS, PW = OBS, "rehearsal-" + os.urandom(6).hex()
fake = tempfile.mkdtemp(prefix="streamy-obs-home-"); cfg = fake + "/Library/Application Support/obs-studio"; movies = fake + "/Movies"
t00 = time.time()
def say(x): print(f"-- [{time.time() - t00:5.1f}s] {x}", flush=True)

def write(path, text): os.makedirs(os.path.dirname(path), exist_ok=True); open(path, "w").write(text)
version = int(subprocess.run(["defaults", "read", "/Applications/OBS.app/Contents/Info", "CFBundleShortVersionString"], capture_output=True, text=True).stdout.split(".")[0])
ini = f"[General]\nFirstRun=true\nLastVersion={version << 24}\nInfoIncrement=99\nEnableAutoUpdates=false\nMacOSPermissionsDialogLastShown=99\n[Basic]\nProfile=Rehearsal\nProfileDir=Rehearsal\nSceneCollection=Rehearsal\nSceneCollectionFile=Rehearsal\n"
write(cfg + "/global.ini", ini); write(cfg + "/user.ini", ini)
os.makedirs(movies)
write(cfg + "/basic/profiles/Rehearsal/basic.ini", f"[General]\nName=Rehearsal\n[Output]\nMode=Simple\nReconnect=true\nRetryDelay=2\nMaxRetries=25\n[SimpleOutput]\nFilePath={movies}\nRecFormat2=mkv\nVBitrate=2500\nStreamEncoder=x264\nRecQuality=Stream\n[Video]\nBaseCX=1280\nBaseCY=720\nOutputCX=1280\nOutputCY=720\nFPSCommon=30\n")
write(cfg + "/plugin_config/obs-websocket/config.json", json.dumps({"alerts_enabled": False, "auth_required": True, "first_load": False, "server_enabled": True, "server_password": PW, "server_port": WS}))
# One capture-card source named after a card this Mac doesn't have, standing in for the ATEM, and no audio devices: no camera or microphone is ever opened.
write(cfg + "/basic/scenes/Rehearsal.json", json.dumps({"name": "Rehearsal", "current_scene": "Scene", "current_program_scene": "Scene", "scene_order": [{"name": "Scene"}],
    "sources": [{"id": "scene", "name": "Scene", "settings": {"id_counter": 1, "items": [{"name": "ATEM", "id": 1, "visible": True, "scale": {"x": 1.0, "y": 1.0}, "pos": {"x": 0.0, "y": 0.0}}]}},
                {"id": "decklink-input", "name": "ATEM", "settings": {"device_name": "UltraStudio HD Mini", "device_hash": "rehearsal_UltraStudio HD Mini"}}]}))
card = fake + "/card"; write(card, "locked")

class own: pid = None  # The second OBS.
def obs_pids(): return {int(p) for p in subprocess.run(["pgrep", "-x", "OBS"], capture_output=True, text=True).stdout.split()}
def launch_obs():
    for f in glob.glob(cfg + "/.sentinel/*"): os.remove(f)  # Otherwise a killed OBS opens next time with a question.
    before = obs_pids()
    subprocess.run(["open", "-n", "-g", "-a", "/Applications/OBS.app", "--env", f"CFFIXED_USER_HOME={fake}", "--args", "--multi", "--disable-updater", "--disable-missing-files-check"], check=True)
    new = wait(lambda: obs_pids() - before, 20); assert new and len(new) == 1, "the second OBS didn't start"
    own.pid = new.pop()
    assert wait(lambda: socket.create_connection(("127.0.0.1", WS), 1).close() or True, 40), "the second OBS didn't open its control port"
def kill_obs():
    if own.pid and own.pid in obs_pids(): os.kill(own.pid, signal.SIGKILL); wait(lambda: own.pid not in obs_pids())
atexit.register(kill_obs)
def loaded_server(): return json.load(open(cfg + "/basic/profiles/Rehearsal/service.json"))["settings"]["server"]
def rig_env(): return {"STREAMY_FAKE_OBS_RUNNING": f"pid:{own.pid}", "OBS_WS_PASSWORD": PW, "STREAMY_FAKE_ATEM": "0", "STREAMY_FAKE_ULTRASTUDIO": card}
