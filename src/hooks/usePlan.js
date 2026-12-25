import { useMemo } from "react";
import {
  isProBusiness,
  isActivePilotAccess,
  canAccessFeature,
  getFeatureLimit,
  getDaysRemaining,
  getPilotDaysRemaining,
  getPilotStaffGraceStatus,
  PLANS,
  PLAN_LIMITS,
  BILLING_ENABLED,
} from "../lib/plans.js";

export function usePlan(business) {
  const isPaidPro = useMemo(() => isProBusiness(business), [business]);
  const hasPilotEntitlement = useMemo(
    () => isActivePilotAccess(business?.pilot_access),
    [business?.pilot_access]
  );
  const isPilot = hasPilotEntitlement && !isPaidPro;
  const isPro = isPaidPro || hasPilotEntitlement;
  const tier = isPro ? (isPaidPro ? business?.plan_tier || PLANS.PRO : PLANS.PRO) : PLANS.FREE;
  const limits = PLAN_LIMITS[tier] || PLAN_LIMITS[PLANS.FREE];
  const daysRemaining = isPilot
    ? getPilotDaysRemaining(business)
    : getDaysRemaining(business);
  const expiresAt = isPilot
    ? business?.pilot_access?.expires_at || null
    : business?.plan_expires_at || null;

  const staffGrace = useMemo(() => getPilotStaffGraceStatus(business), [business]);
  const canAccess = (featureKey) => canAccessFeature(business, featureKey);
  const getLimit = (limitKey) => getFeatureLimit(business, limitKey);

  return {
    isPro,
    isPaidPro,
    isPilot,
    tier,
    planLabel: isPaidPro ? "Pro" : isPilot ? "Pilot" : "Free",
    limits,
    daysRemaining,
    expiresAt,
    staffGraceActive: staffGrace.active,
    staffGraceExpired: staffGrace.expired,
    staffGraceEndsAt: staffGrace.endsAt,
    staffGraceDaysRemaining: staffGrace.daysRemaining,
    billingEnabled: BILLING_ENABLED,
    canAccess,
    getLimit,
  };
}
