import { isSupabaseConfigured, supabase } from "../lib/supabase.js";
import { toBusiness } from "./businessService.js";
import {
  getActiveStaffSession,
  clearActiveStaffSession,
  loginWithStaffId,
} from "./staffService.js";

function requireSupabase() {
  if (!isSupabaseConfigured || !supabase) {
    throw new Error("Supabase is not configured. Add the project URL and anon key to .env.");
  }

  return supabase;
}

export async function getSession() {
  // Check active staff session first if present
  const staffSession = getActiveStaffSession();
  if (staffSession) return staffSession;

  if (!isSupabaseConfigured) return null;

  const { data, error } = await requireSupabase().auth.getSession();
  if (error) throw error;
  return data.session;
}

export function subscribeToAuthChanges(callback) {
  if (!isSupabaseConfigured) return () => {};

  const {
    data: { subscription },
  } = requireSupabase().auth.onAuthStateChange((event, session) => callback(session, event));

  return () => subscription.unsubscribe();
}

export async function signUpWithBusiness({
  businessName,
  businessPhone,
  businessEmail,
  location,
  ownerName,
  ownerEmail,
  password,
}) {
  const { data, error } = await requireSupabase().auth.signUp({
    email: ownerEmail,
    password,
    options: {
      data: {
        full_name: ownerName,
        business_name: businessName,
        business_phone: businessPhone,
        business_email: businessEmail,
        business_location: location,
      },
    },
  });

  if (error) throw error;
  return data;
}

export async function signIn({ email, password }) {
  clearActiveStaffSession();
  const { data, error } = await requireSupabase().auth.signInWithPassword({ email, password });
  if (error) throw error;
  return data;
}

export async function signInWithStaffId({ staffId, password }) {
  return loginWithStaffId({ staffId, password });
}

export async function sendPasswordReset(email) {
  const { error } = await requireSupabase().auth.resetPasswordForEmail(email, {
    redirectTo: window.location.origin,
  });
  if (error) throw error;
}

export async function updatePassword(password) {
  const { error } = await requireSupabase().auth.updateUser({ password });
  if (error) throw error;
}

export async function signOut() {
  clearActiveStaffSession();
  if (!isSupabaseConfigured) return;

  const { error } = await requireSupabase().auth.signOut();
  if (error) throw error;
}

export async function getWorkspace(userId) {
  const { data, error } = await requireSupabase()
    .from("business_members")
    .select("role, businesses(*)")
    .eq("user_id", userId)
    .limit(1)
    .maybeSingle();

  if (error) throw error;
  if (!data?.businesses) return null;

  // Pilot entitlement is a separate, server-owned record. The RLS policy on
  // business_pilot_access limits this lookup to members of this business.
  let pilotAccess = null;
  const { data: pilotData, error: pilotError } = await requireSupabase()
    .from("business_pilot_access")
    .select("status, granted_at, expires_at, revoked_at")
    .eq("business_id", data.businesses.id)
    .maybeSingle();

  if (pilotError) {
    // Allow staged deployment where the frontend is briefly ahead of the DB
    // migration, but fail on all other data/permission errors.
    if (!["42P01", "PGRST205"].includes(pilotError.code)) throw pilotError;
    console.warn("[authService] Pilot access table is not available yet; treating this business as non-pilot.");
  } else {
    pilotAccess = pilotData;
  }

  return {
    role: data.role,
    business: toBusiness({ ...data.businesses, pilot_access: pilotAccess }),
  };
}
