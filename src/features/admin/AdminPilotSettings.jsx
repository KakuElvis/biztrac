import { useCallback, useEffect, useState } from "react";
import { CalendarClock, RefreshCw, Save, ShieldCheck, ToggleLeft, ToggleRight } from "lucide-react";
import { getPilotSettings, setPilotRegistration } from "../../services/adminService.js";
import { showToast } from "../../lib/toast.js";

function formatDate(value) {
  if (!value) return "Not recorded";
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? "Not recorded" : date.toLocaleString();
}

export function AdminPilotSettings() {
  const [settings, setSettings] = useState(null);
  const [durationDays, setDurationDays] = useState("60");
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");

  const loadSettings = useCallback(async () => {
    setLoading(true);
    setError("");
    try {
      const result = await getPilotSettings();
      setSettings(result);
      setDurationDays(String(result.duration_days ?? 60));
    } catch (err) {
      setError(err.message || "Unable to load pilot settings.");
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    loadSettings();
  }, [loadSettings]);

  const saveSettings = async (registrationOpen) => {
    setSaving(true);
    setError("");
    try {
      const result = await setPilotRegistration({
        registrationOpen,
        durationDays,
      });
      setSettings(result);
      setDurationDays(String(result.duration_days ?? 60));
      showToast(
        result.registration_open
          ? "Pilot registration is now open."
          : "Pilot registration is now closed.",
        { type: "success" }
      );
    } catch (err) {
      setError(err.message || "Unable to update pilot settings.");
      showToast(err.message || "Unable to update pilot settings.", { type: "error" });
    } finally {
      setSaving(false);
    }
  };

  if (loading) {
    return <div className="rounded-3xl border border-slate-200 bg-white p-6 text-sm font-semibold text-slate-500">Loading pilot settings…</div>;
  }

  if (!settings) {
    return (
      <section className="rounded-3xl border border-rose-200 bg-white p-6 space-y-3">
        <h2 className="text-lg font-black text-slate-900">Pilot controls unavailable</h2>
        <p className="text-sm text-rose-700">{error || "Pilot settings could not be loaded."}</p>
        <button type="button" onClick={loadSettings} className="rounded-xl bg-purple-700 px-4 py-2 text-xs font-bold text-white">Retry</button>
      </section>
    );
  }

  return (
    <div className="space-y-5">
      <section className="rounded-3xl border border-purple-200 bg-white p-5 sm:p-6 shadow-xs">
        <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
          <div className="flex items-start gap-3">
            <div className="grid h-11 w-11 shrink-0 place-items-center rounded-2xl bg-purple-100 text-purple-700">
              <ShieldCheck className="h-5 w-5" />
            </div>
            <div>
              <h2 className="text-lg font-black text-slate-900">Business pilot registration</h2>
              <p className="mt-1 max-w-2xl text-sm text-slate-500">
                Control whether newly registered businesses receive pilot access. Closing registration does not revoke access already granted.
              </p>
            </div>
          </div>
          <span className={`inline-flex w-fit items-center gap-1.5 rounded-full px-3 py-1 text-xs font-black ${settings.registration_open ? "bg-emerald-100 text-emerald-800" : "bg-slate-100 text-slate-700"}`}>
            {settings.registration_open ? <ToggleRight className="h-4 w-4" /> : <ToggleLeft className="h-4 w-4" />}
            {settings.registration_open ? "Registration open" : "Registration closed"}
          </span>
        </div>

        <div className="mt-6 grid gap-4 sm:grid-cols-[minmax(0,220px)_1fr]">
          <label className="space-y-1.5">
            <span className="text-xs font-black uppercase tracking-wide text-slate-500">Pilot duration (days)</span>
            <input
              type="number"
              min="1"
              max="365"
              step="1"
              value={durationDays}
              onChange={(event) => setDurationDays(event.target.value)}
              disabled={saving}
              className="w-full rounded-xl border border-slate-200 px-3 py-2.5 text-sm font-bold text-slate-900 outline-none focus:border-purple-500 focus:ring-2 focus:ring-purple-100"
            />
            <span className="block text-[11px] text-slate-400">Applies to businesses registering after the setting is saved.</span>
          </label>
          <div className="rounded-2xl bg-slate-50 p-4 text-xs text-slate-600">
            <div className="flex items-center gap-2 font-bold text-slate-800"><CalendarClock className="h-4 w-4 text-purple-600" /> Setting history</div>
            <p className="mt-2">Last opened: {formatDate(settings.opened_at)}</p>
            <p className="mt-1">Last closed: {formatDate(settings.closed_at)}</p>
            <p className="mt-1">Last updated: {formatDate(settings.updated_at)}</p>
          </div>
        </div>

        {error ? <p role="alert" className="mt-4 rounded-xl bg-rose-50 p-3 text-xs font-semibold text-rose-700">{error}</p> : null}

        <div className="mt-5 flex flex-wrap items-center gap-2">
          <button
            type="button"
            disabled={saving}
            onClick={() => saveSettings(settings.registration_open)}
            className="inline-flex items-center gap-2 rounded-xl border border-purple-200 bg-purple-50 px-4 py-2.5 text-xs font-black text-purple-700 transition hover:bg-purple-100 disabled:cursor-not-allowed disabled:opacity-50"
          >
            <Save className="h-4 w-4" /> Save duration
          </button>
          <button
            type="button"
            disabled={saving || settings.registration_open}
            onClick={() => saveSettings(true)}
            className="inline-flex items-center gap-2 rounded-xl bg-emerald-600 px-4 py-2.5 text-xs font-black text-white transition hover:bg-emerald-700 disabled:cursor-not-allowed disabled:opacity-50"
          >
            <Save className="h-4 w-4" /> Open pilot registration
          </button>
          <button
            type="button"
            disabled={saving || !settings.registration_open}
            onClick={() => saveSettings(false)}
            className="inline-flex items-center gap-2 rounded-xl border border-rose-200 bg-rose-50 px-4 py-2.5 text-xs font-black text-rose-700 transition hover:bg-rose-100 disabled:cursor-not-allowed disabled:opacity-50"
          >
            <ToggleLeft className="h-4 w-4" /> Close pilot registration
          </button>
          <button
            type="button"
            disabled={saving}
            onClick={loadSettings}
            className="inline-flex items-center gap-2 rounded-xl border border-slate-200 px-4 py-2.5 text-xs font-bold text-slate-600 hover:bg-slate-50 disabled:opacity-50"
          >
            <RefreshCw className={`h-4 w-4 ${saving ? "animate-spin" : ""}`} /> Refresh
          </button>
        </div>
        <p className="mt-4 text-[11px] leading-relaxed text-slate-400">
          Every change is checked by the database for Super Admin authority and recorded in the platform audit log.
        </p>
      </section>
    </div>
  );
}
