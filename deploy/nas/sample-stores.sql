\set ON_ERROR_STOP on
BEGIN;

SELECT 1 / (current_database() = ('nas_' || :'product'))::integer AS correct_database;

-- The historical migrations create a Tapkin template in every empty database.
-- Remove it only during first provision of a different product.
CREATE TEMP TABLE nas_template_store ON COMMIT DROP AS
SELECT "id" FROM "Store"
WHERE "id" = '00000000-0000-4000-8000-000000000001'
  AND "slug" = 'tapkin'
  AND :'product' IN ('kosykin', 'assistant')
  AND NOT EXISTS (SELECT FROM "Store" WHERE "slug" = :'product');

SELECT 1 / (NOT EXISTS (SELECT FROM nas_template_store) OR
            (NOT EXISTS (SELECT FROM "User") AND NOT EXISTS (SELECT FROM "Product")
             AND NOT EXISTS (SELECT FROM "Order") AND NOT EXISTS (SELECT FROM "NFCTag")))::integer AS fresh_template;

DELETE FROM "LandingPageSection" WHERE "storeId" IN (SELECT "id" FROM nas_template_store);
DELETE FROM "ContentPage" WHERE "storeId" IN (SELECT "id" FROM nas_template_store);
DELETE FROM "Packaging" WHERE "storeId" IN (SELECT "id" FROM nas_template_store);
DELETE FROM "StoreDomain" WHERE "storeId" IN (SELECT "id" FROM nas_template_store);
DELETE FROM "Store" WHERE "id" IN (SELECT "id" FROM nas_template_store);
INSERT INTO "Store" ("id", "slug", "name", "displayName", "status", "seoTitle", "seoDescription", "capabilities", "updatedAt")
SELECT gen_random_uuid(), slug, label, label, 'ACTIVE', label, 'Private staging',
       CASE WHEN slug = 'tapkin' THEN ARRAY['COMMERCE','NFC','DIGITAL_PROFILE','PET_PROFILE']::"StoreCapability"[]
            WHEN slug = 'kosykin' THEN ARRAY['COMMERCE','CUSTOM_PERSONALISATION']::"StoreCapability"[]
            ELSE ARRAY[]::"StoreCapability"[] END,
       CURRENT_TIMESTAMP
FROM (VALUES ('tapkin', 'Tapkin'), ('kosykin', 'Kosykin'), ('assistant', 'Business assistants')) AS brands(slug, label)
WHERE slug = :'product'
ON CONFLICT ("slug") DO NOTHING;

SELECT 1 / (count(*) = 1 AND min("slug") = :'product')::integer AS isolated_store
FROM "Store";

DELETE FROM "StoreDomain"
WHERE "id" IN (
  '00000000-0000-4000-8100-000000000001', '00000000-0000-4000-8100-000000000002',
  '00000000-0000-4000-8100-000000000003', '00000000-0000-4000-8100-000000000004',
  '00000000-0000-4000-8100-000000000005', '00000000-0000-4000-8100-000000000006'
);

UPDATE "StoreDomain"
SET "isPrimary" = false, "updatedAt" = CURRENT_TIMESTAMP
WHERE "environment" = 'STAGING' AND "isPrimary" AND "hostname" <> :'hostname';

INSERT INTO "StoreDomain" ("id", "storeId", "environment", "hostname", "isPrimary", "updatedAt")
SELECT gen_random_uuid(), "id", 'STAGING', :'hostname', true, CURRENT_TIMESTAMP
FROM "Store"
WHERE "slug" = :'product' AND :'product' <> 'assistant'
ON CONFLICT ("environment", "hostname") DO UPDATE
SET "isPrimary" = true, "updatedAt" = CURRENT_TIMESTAMP
WHERE "StoreDomain"."storeId" = EXCLUDED."storeId";

COMMIT;
