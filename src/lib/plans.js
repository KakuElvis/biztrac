/**
 * BizTrac Subscription & Plan Configuration Module
 *
 * Defines the available plans (Free vs. Pro), the gated feature identifiers,
 * resource quota limits, and pricing tiers.
 */

// Keep billing disabled until a verified payment flow is reintroduced.
export const BILLING_ENABLED = false;

export const PLANS = Object.freeze({
  FREE: "free",
  PRO: "pro",
  ENTERPRISE: "enterprise",
});

export const PRO_FEATURES = Object.freeze({
  UNLIMITED_PRODUCTS: "unlimited_products",
  MULTI_STAFF: "multi_staff",
  INVOICING: "invoicing",
  PROFIT_ANALYTICS: "profit_analytics",
  TAX_REPORTS: "tax_reports",
  DATA_EXPORT: "data_export",
  WHATSAPP_STATEMENTS: "whatsapp_statements",
  BARCODE_WEDGE: "barcode_wedge",
});

export const PLAN_LIMITS = Object.freeze({
  [PLANS.FREE]: {
    maxProducts: 50,
    maxStaff: 1, // Only store owner
    canViewProfit: false,
    canUseInvoices: false,
    canExportReports: false,
    canUseTaxReports: false,
    canUseWhatsAppStatements: false,
  },
  [PLANS.PRO]: {
    maxProducts: Infinity,
    maxStaff: Infinity,
    canViewProfit: true,
    canUseInvoices: true,
    canExportReports: true,
    canUseTaxReports: true,
    canUseWhatsAppStatements: true,
  },
  [PLANS.ENTERPRISE]: {
    maxProducts: Infinity,
    maxStaff: Infinity,
    canViewProfit: true,
    canUseInvoices: true,
    canExportReports: true,
    canUseTaxReports: true,
    canUseWhatsAppStatements: true,
  },
});

export const PLAN_PRICING = Object.freeze({
  monthly: {
    id: "monthly",
    label: "Monthly",
    amount: 60,
    currency: "GHS",
    period: "month",
    durationDays: 30,
    description: "Full Pro features billed monthly.",
  },
  annual: {
    id: "annual",
    label: "Annual",
    amount: 600,
    currency: "GHS",
    period: "year",
    durationDays: 365,
    description: "Save 17% (2 months free) with annual billing.",
    savingsBadge: "Save 17%",
  },
});

export const PRO_PERKS = Object.freeze([
  {
    feature: PRO_FEATURES.UNLIMITED_PRODUCTS,
    title: "Unlimited Products & Barcodes",
    description: "Stock thousands of products with instant hardware barcode scanning.",
  },
  {
    feature: PRO_FEATURES.MULTI_STAFF,
    title: "Multi-Staff & Cashier PINs",
    description: "Add cashiers with private PINs, automatic lockout, and cashier mode simulation.",
  },
  {
    feature: PRO_FEATURES.INVOICING,
    title: "Commercial Invoices & Estimates",
    description: "Generate professional branded PDF invoices, quotations, and proforma bills.",
  },
  {
    feature: PRO_FEATURES.PROFIT_ANALYTICS,
    title: "Gross & Net Profit Tracking",
    description: "Track true margins with weighted average cost (AVCO) stock restock history.",
  },
  {
    feature: PRO_FEATURES.TAX_REPORTS,
    title: "Ghana VAT Act 1151 Tax Reports",
    description: "Detailed breakdown of VAT (15%), NHIL (2.5%), and GETFund (2.5%) for GRA filings.",
  },
  {
    feature: PRO_FEATURES.WHATSAPP_STATEMENTS,
    title: "WhatsApp Debt Reminders",
    description: "Send automated account statements and debt reminder messages directly on WhatsApp.",
  },
  {
    feature: PRO_FEATURES.DATA_EXPORT,
    title: "Excel & CSV Accountant Exports",
    description: "Export sales, expenses, and customer ledgers directly into spreadsheets.",
  },
]);

/**
 * Checks whether a business holds an active paid Pro or Enterprise subscription.
 * Pilot access is intentionally evaluated separately and never changes paid fields.
 */
export function isProBusiness(business, now = Date.now()) {
  if (!business) return false;
  const tier = (business.plan_tier || "").toLowerCase();
  if (tier !== PLANS.PRO && tier !== PLANS.ENTERPRISE) return false;
  if (!business.plan_expires_at) return true;

  const expiry = new Date(business.plan_expires_at).getTime();
  return Number.isFinite(expiry) && expiry > now;
}

export function isActivePilotAccess(pilotAccess, now = Date.now()) {
  if (!pilotAccess || pilotAccess.status !== "active" || !pilotAccess.expires_at) return false;
  const expiry = new Date(pilotAccess.expires_at).getTime();
  return Number.isFinite(expiry) && expiry > now;
}

export function hasProAccess(business, now = Date.now()) {
  return isProBusiness(business, now) || isActivePilotAccess(business?.pilot_access, now);
}

function daysUntil(timestamp, now = Date.now()) {
  const expiry = new Date(timestamp).getTime();
  if (!Number.isFinite(expiry) || expiry <= now) return 0;
  return Math.max(0, Math.ceil((expiry - now) / (1000 * 60 * 60 * 24)));
}

/** Returns the number of days remaining on a paid subscription. */
export function getDaysRemaining(business, now = Date.now()) {
  if (!isProBusiness(business, now)) return 0;
  if (!business.plan_expires_at) return 999;
  return daysUntil(business.plan_expires_at, now);
}

/** Returns the number of days remaining on a pilot entitlement. */
export function getPilotDaysRemaining(business, now = Date.now()) {
  if (!isActivePilotAccess(business?.pilot_access, now)) return 0;
  return daysUntil(business.pilot_access.expires_at, now);
}

/**
 * Returns the staff-only grace state after a pilot expires or is revoked.
 * This does not extend Pro feature access; it only describes the seven-day
 * period in which existing staff accounts may continue working.
 */
export function getPilotStaffGraceStatus(business, now = Date.now()) {
  if (isProBusiness(business, now)) {
    return { active: false, expired: false, endsAt: null, daysRemaining: 0 };
  }

  const pilot = business?.pilot_access;
  if (!pilot || !["active", "expired", "revoked"].includes(pilot.status)) {
    return { active: false, expired: false, endsAt: null, daysRemaining: 0 };
  }

  const pilotExpiry = new Date(pilot.expires_at || '').getTime();
  const isRevoked = pilot.status === 'revoked';
  const hasEnded = isRevoked || pilot.status === 'expired' || (Number.isFinite(pilotExpiry) && pilotExpiry <= now);
  if (!hasEnded) {
    return { active: false, expired: false, endsAt: null, daysRemaining: 0 };
  }

  const revokedAt = isRevoked ? new Date(pilot.revoked_at || pilot.expires_at || '').getTime() : NaN;
  const endedAt = Number.isFinite(revokedAt) ? revokedAt : pilotExpiry;
  if (!Number.isFinite(endedAt)) {
    return { active: false, expired: false, endsAt: null, daysRemaining: 0 };
  }

  const endsAt = new Date(endedAt + 7 * 24 * 60 * 60 * 1000).toISOString();
  const active = endedAt + 7 * 24 * 60 * 60 * 1000 > now;
  return {
    active,
    expired: !active,
    endsAt,
    daysRemaining: active ? daysUntil(endsAt, now) : 0,
  };
}

/**
 * Checks if a business has access to a specific gated feature.
 */
export function canAccessFeature(business, featureKey) {
  if (hasProAccess(business)) return true;

  const limits = PLAN_LIMITS[PLANS.FREE];
  switch (featureKey) {
    case PRO_FEATURES.MULTI_STAFF:
      return limits.maxStaff > 1;
    case PRO_FEATURES.INVOICING:
      return limits.canUseInvoices;
    case PRO_FEATURES.PROFIT_ANALYTICS:
      return limits.canViewProfit;
    case PRO_FEATURES.TAX_REPORTS:
      return limits.canUseTaxReports;
    case PRO_FEATURES.DATA_EXPORT:
      return limits.canExportReports;
    case PRO_FEATURES.WHATSAPP_STATEMENTS:
      return limits.canUseWhatsAppStatements;
    case PRO_FEATURES.UNLIMITED_PRODUCTS:
      return false;
    default:
      return true;
  }
}

/**
 * Returns numeric limit for a business (e.g. maxProducts, maxStaff).
 */
export function getFeatureLimit(business, limitKey) {
  const hasAccess = hasProAccess(business);
  const tier = hasAccess ? PLANS.PRO : PLANS.FREE;
  return PLAN_LIMITS[tier]?.[limitKey] ?? 0;
}
