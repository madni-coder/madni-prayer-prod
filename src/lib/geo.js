
const withTimeout = (p, ms) =>
    Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error("TIMEOUT")), ms))]);

// Helper: use Tauri native geolocation (fast, FusedLocationProvider) when available,
// otherwise fall back to browser navigator.geolocation
// Android reports `location` as "prompt" when only Approximate (coarse) was granted,
// which re-opened the permission dialog on every launch. Coarse is enough for us.
const granted = (p) => p.location === "granted" || p.coarseLocation === "granted";
const ASKED = "geo_permission_asked";

// ask=false: never show the OS dialog, just use the permission if we already have it.
async function getNativeLocation(ask = true) {
    try {
        const { getCurrentPosition, requestPermissions, checkPermissions } = await import("@tauri-apps/plugin-geolocation");
        const perm = await checkPermissions();
        if (!granted(perm)) {
            if (!ask || perm.location === "denied") throw new Error("PERMISSION_DENIED");
            try { localStorage.setItem(ASKED, "1"); } catch { }
            if (!granted(await requestPermissions(["location"]))) throw new Error("PERMISSION_DENIED");
        }
        // Android ignores `timeout` for getCurrentPosition (plugin docs), so an
        // offline request can hang forever; every attempt gets its own JS timeout.
        //  1. High accuracy (an OS fix ≤30 min old comes back instantly): Wi-Fi/cell
        //     when online, GPS chip when offline. Low accuracy is skipped: offline it
        //     only fails, after wasting seconds.
        //  2. Last fix the phone has from any app ≤24 h old: right city in practice.
        let pos;
        for (const [high, age, ms] of [[true, 18e5, 15000], [false, 864e5, 3000]]) {
            try {
                pos = await withTimeout(getCurrentPosition({ enableHighAccuracy: high, timeout: ms, maximumAge: age }), ms);
                break;
            } catch (e) {
                if (String(e).includes("PERMISSION")) throw e;
                console.warn("[geo] attempt failed", high, age, e);
            }
        }
        if (!pos) throw new Error("LOCATION_UNAVAILABLE");
        return { lat: pos.coords.latitude, lon: pos.coords.longitude };
    } catch (e) {
        console.warn("[geo] native failed", e);
        // Not in Tauri or plugin unavailable — fall back to browser API
        return null;
    }
}

function getBrowserLocation(options) {
    return new Promise((resolve, reject) => {
        if (!navigator.geolocation) return reject({ code: 2 });
        navigator.geolocation.getCurrentPosition(
            pos => resolve({ lat: pos.coords.latitude, lon: pos.coords.longitude }),
            err => reject(err),
            options
        );
    });
}

const inTauri = () => typeof window !== "undefined" && !!window.__TAURI_INTERNALS__;

// Use for automatic (non-tapped) lookups such as app launch: asks only the very first
// time, afterwards silently uses an existing permission and never re-prompts.
export const getLocationQuietly = () => {
    let asked = false;
    try { asked = !!localStorage.getItem(ASKED); } catch { }
    return getLocation({ ask: !asked });
};

export async function getLocation({ ask = true } = {}) {
    // Try native Tauri plugin first (fast on Android), fallback to browser
    const native = await getNativeLocation(ask);
    if (native) return native;
    // In the app the browser API only shows WebKit's "localhost would like to use your location" popup.
    if (inTauri()) throw { code: 1 };
    return getBrowserLocation({ timeout: 10000, maximumAge: 60000, enableHighAccuracy: false });
}

// In the Tauri app, route navigator.geolocation.getCurrentPosition through the native plugin so no
// page ever triggers WebKit's own "localhost" permission popup. Call once on app start.
export function installTauriGeolocationShim() {
    if (!inTauri() || !navigator.geolocation || navigator.geolocation.__rhShim) return;
    navigator.geolocation.getCurrentPosition = (ok, fail) => {
        getNativeLocation().then(
            (l) => l
                ? ok({ coords: { latitude: l.lat, longitude: l.lon, accuracy: 50 }, timestamp: Date.now() })
                : fail && fail({ code: 1, PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3, message: "Location unavailable" })
        );
    };
    navigator.geolocation.__rhShim = true;
}
