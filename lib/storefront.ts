import { parsePickupConfig } from "@/lib/local-pickup";
import { parseIntegrationConfig, type IntegrationConfig } from "@/lib/integration-config";
import { parseAccountConfig, type AccountConfig } from "@/lib/account-config";
import { cache } from "react";
import type { CSSProperties } from "react";
import { headers } from "next/headers";
import {
  DeploymentEnvironment,
  Prisma,
  StoreCapability,
  StoreStatus,
} from "@prisma/client";
import { z } from "zod";
import {
  currentAppEnvironment,
  getRuntimeConfig,
  type AppEnvironment,
} from "@/lib/config";
import { db } from "@/lib/db";
import {
  parseFooterConfig,
  parseHeaderConfig,
  type FooterConfig,
  type HeaderConfig,
} from "@/lib/site-chrome";
import { parsePetProfileConfig, type PetProfileConfig } from "@/lib/pet-profile-cms";
import {
  baseVisualThemeKeys,
  defaultStoreThemePalettes,
  storefrontThemeSchema,
  type StorefrontTheme,
} from "@/lib/storefront-theme";
import { typographyVariables } from "@/lib/typography";

export {
  baseVisualThemeKeys,
  defaultStoreThemePalettes,
  storefrontThemeSchema,
} from "@/lib/storefront-theme";
export type { BaseVisualTheme, StorefrontTheme } from "@/lib/storefront-theme";

export const TAPKIN_STORE_ID = "00000000-0000-4000-8000-000000000001";

const homepageSchema = z.object({
  variant: z.enum(["tapkin", "home-demo", "editorial"]).default("editorial"),
  heroEyebrow: z.string().trim().max(100).default("Thoughtfully made"),
  heroHeadline: z
    .string()
    .trim()
    .max(180)
    .default("Useful products for everyday life"),
  heroDescription: z
    .string()
    .trim()
    .max(360)
    .default("Designed with care and made for real life."),
  primaryCtaLabel: z.string().trim().max(50).default("Shop products"),
  primaryCtaHref: z
    .string()
    .regex(/^\/(?!\/)/)
    .default("/shop"),
});

type StoreWithDomains = Prisma.StoreGetPayload<{ include: { domains: true } }>;

export type StorefrontHomepage = z.infer<typeof homepageSchema>;
export type Storefront = {
  id: string;
  slug: string;
  name: string;
  displayName: string;
  legalName: string | null;
  status: StoreStatus;
  logoUrl: string | null;
  faviconUrl: string | null;
  supportEmail: string;
  country: string;
  currency: string;
  timezone: string;
  theme: StorefrontTheme;
  homepage: StorefrontHomepage;
  seoTitle: string;
  seoDescription: string;
  googleSiteVerification?: string | null;
  socialImageUrl: string | null;
  organization: Record<string, unknown>;
  socialLinks: Record<string, string>;
  shippingConfig: { flatRateCents: number; freeOverCents: number; pickup?: import("@/lib/local-pickup").PickupConfig };
  headerConfig: HeaderConfig;
  footerConfig: FooterConfig;
  accountConfig?: AccountConfig;
  integrations?: IntegrationConfig;
  petProfileConfig: PetProfileConfig;
  defaultLocale: string;
  enabledLocales: string[];
  capabilities: StoreCapability[];
  paymentProfileKey: string | null;
  secondPurchaseRewardEnabled: boolean;
  secondPurchaseRewardAmountCents: number;
  secondPurchaseRewardValidityDays: number;
  secondPurchaseRewardMinimumCents: number;
  hostname: string;
  origin: string;
  environment: DeploymentEnvironment;
};

export class UnknownStorefrontError extends Error {
  constructor(readonly hostname: string) {
    super(`No store is configured for host ${hostname}`);
  }
}

export function deploymentEnvironment(
  environment: AppEnvironment,
): DeploymentEnvironment {
  return environment.toUpperCase() as DeploymentEnvironment;
}

export function normaliseRequestHost(value: string): string {
  const raw = value.trim().toLowerCase();
  if (!raw || raw.length > 253 || /[\s/@\\,]/.test(raw))
    throw new UnknownStorefrontError("invalid-host");
  try {
    const hostname = new URL(`http://${raw}`).hostname.toLowerCase();
    if (!hostname || hostname.includes("%") || hostname.endsWith("."))
      throw new Error("invalid");
    return hostname;
  } catch {
    throw new UnknownStorefrontError("invalid-host");
  }
}

function asObject(value: Prisma.JsonValue): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
}

function mapStorefront(
  row: StoreWithDomains,
  hostname: string,
  environment: DeploymentEnvironment,
): Storefront {
  const primary =
    row.domains.find(
      (domain) => domain.environment === environment && domain.isPrimary,
    ) ?? row.domains.find((domain) => domain.environment === environment);
  if (!primary) throw new UnknownStorefrontError(hostname);
  const shipping = asObject(row.shippingConfig);
  return {
    id: row.id,
    slug: row.slug,
    name: row.name,
    displayName: row.displayName,
    legalName: row.legalName,
    status: row.status,
    logoUrl: row.logoUrl,
    faviconUrl: row.faviconUrl,
    supportEmail: row.supportEmail ?? "hello@example.com",
    country: row.country,
    currency: row.currency,
    timezone: row.timezone,
    theme: storefrontThemeSchema.parse(row.theme),
    homepage: homepageSchema.parse(row.homepage),
    seoTitle: row.seoTitle,
    seoDescription: row.seoDescription,
    googleSiteVerification: row.googleSiteVerification,
    socialImageUrl: row.socialImageUrl,
    organization: asObject(row.organization),
    socialLinks: asObject(row.socialLinks) as Record<string, string>,
    shippingConfig: {
      pickup: parsePickupConfig(shipping.pickup),
      flatRateCents:
        typeof shipping.flatRateCents === "number"
          ? shipping.flatRateCents
          : 900,
      freeOverCents:
        typeof shipping.freeOverCents === "number"
          ? shipping.freeOverCents
          : 6000,
    },
    headerConfig: parseHeaderConfig(row.headerConfig),
    footerConfig: parseFooterConfig(row.footerConfig),
    accountConfig: parseAccountConfig(row.accountConfig),
    integrations: parseIntegrationConfig(asObject(row.accountConfig).integrations),
    petProfileConfig: parsePetProfileConfig(row.petProfileConfig),
    defaultLocale: row.defaultLocale,
    enabledLocales: row.enabledLocales,
    capabilities: row.capabilities,
    paymentProfileKey: row.paymentProfileKey,
    secondPurchaseRewardEnabled: row.secondPurchaseRewardEnabled,
    secondPurchaseRewardAmountCents: row.secondPurchaseRewardAmountCents,
    secondPurchaseRewardValidityDays: row.secondPurchaseRewardValidityDays,
    secondPurchaseRewardMinimumCents: row.secondPurchaseRewardMinimumCents,
    hostname,
    origin: storeDomainOrigin(primary),
    environment,
  };
}

function developmentFallback(hostname: string): Storefront {
  return {
    id: TAPKIN_STORE_ID,
    slug: "tapkin",
    name: "Tapkin",
    displayName: "Tapkin",
    legalName: null,
    status: StoreStatus.ACTIVE,
    logoUrl: null,
    faviconUrl: null,
    supportEmail: "hello@example.com",
    country: "AU",
    currency: "AUD",
    timezone: "Australia/Adelaide",
    theme: storefrontThemeSchema.parse({}),
    homepage: homepageSchema.parse({
      variant: "tapkin",
      heroEyebrow: "Smart products, thoughtfully connected",
      heroHeadline: "Useful objects with a digital superpower",
      heroDescription:
        "Personalised products made in Australia with 3D printing, NFC and QR.",
      primaryCtaLabel: "Shop smart products",
    }),
    seoTitle: "Tapkin Smart Products",
    seoDescription:
      "Personalised smart products combining 3D printing, NFC, QR and secure digital profiles.",
    socialImageUrl: null,
    organization: { type: "Organization", name: "Tapkin" },
    socialLinks: {},
    shippingConfig: { flatRateCents: 900, freeOverCents: 6000 },
    headerConfig: parseHeaderConfig({}),
    footerConfig: parseFooterConfig({}),
    petProfileConfig: parsePetProfileConfig({}),
    defaultLocale: "en-AU",
    enabledLocales: ["en-AU", "es-CO"],
    capabilities: Object.values(StoreCapability),
    paymentProfileKey: null,
    secondPurchaseRewardEnabled: true,
    secondPurchaseRewardAmountCents: 1000,
    secondPurchaseRewardValidityDays: 90,
    secondPurchaseRewardMinimumCents: 0,
    hostname,
    origin: "http://localhost:3000",
    environment: DeploymentEnvironment.DEVELOPMENT,
  };
}

export async function resolveStorefront(
  host: string,
  appEnvironment: AppEnvironment = currentAppEnvironment(),
): Promise<Storefront> {
  const hostname = normaliseRequestHost(host);
  const environment = deploymentEnvironment(appEnvironment);
  if (!process.env.DATABASE_URL) {
    if (
      appEnvironment === "development" &&
      ["localhost", "127.0.0.1"].includes(hostname)
    )
      return developmentFallback(hostname);
    throw new UnknownStorefrontError(hostname);
  }
  const domain = await db.storeDomain.findUnique({
    where: { environment_hostname: { environment, hostname } },
    include: { store: { include: { domains: true } } },
  });
  if (!domain || (process.env.NAS_STAGING_PRODUCT && domain.store.slug !== process.env.NAS_STAGING_PRODUCT)) throw new UnknownStorefrontError(hostname);
  return mapStorefront(domain.store, hostname, environment);
}

export const getCurrentStorefront = cache(async (): Promise<Storefront> => {
  const requestHeaders = await headers();
  const configuredHost = new URL(getRuntimeConfig().appUrl).host;
  return resolveStorefront(requestHeaders.get("host") ?? configuredHost);
});

export function hasStoreCapability(
  store: Pick<Storefront, "capabilities">,
  capability: StoreCapability,
) {
  return store.capabilities.includes(capability);
}

export function supportsPetProfiles(store: Pick<Storefront, "capabilities">) {
  return hasStoreCapability(store, StoreCapability.NFC) && hasStoreCapability(store, StoreCapability.PET_PROFILE);
}

export function storeDomainOrigin(domain: {
  protocol: string;
  hostname: string;
  port: number | null;
}) {
  return `${domain.protocol}://${domain.hostname}${domain.port ? `:${domain.port}` : ""}`;
}

export function isStoreCommerceAvailable(
  store: Pick<Storefront, "capabilities" | "status">,
) {
  return (
    store.status === StoreStatus.ACTIVE &&
    hasStoreCapability(store, StoreCapability.COMMERCE)
  );
}

export function storeThemeStyle(theme: StorefrontTheme): CSSProperties {
  const basePalette =
    defaultStoreThemePalettes[theme.baseTheme] ??
    defaultStoreThemePalettes.CORAL;
  return {
    "--store-accent": basePalette.accent,
    "--store-accent-secondary": basePalette.deep,
    "--store-background": basePalette.soft,
    "--store-foreground": basePalette.deep,
    "--store-radius": theme.radius,
    ...Object.fromEntries(
      baseVisualThemeKeys.flatMap((key) => {
        const palette = defaultStoreThemePalettes[key];
        const slug = key.toLowerCase();
        return [
          [`--theme-${slug}-accent`, palette.accent],
          [`--theme-${slug}-soft`, palette.soft],
          [`--theme-${slug}-deep`, palette.deep],
          [`--theme-${slug}-contrast`, palette.contrast],
        ];
      }),
    ),
    ...typographyVariables("store-body", theme.typography.body),
    ...typographyVariables("store-heading", theme.typography.heading),
    ...typographyVariables("store-eyebrow", theme.typography.eyebrow),
    ...typographyVariables("store-button", theme.typography.button),
    ...typographyVariables("store-card", theme.typography.card),
  } as CSSProperties;
}
