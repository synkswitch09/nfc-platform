\set ON_ERROR_STOP on
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '30s';

SELECT s."slug",
       (SELECT count(*) FROM "Product" p WHERE p."storeId" = s.id) AS products,
       (SELECT count(*) FROM "ProductVariant" v JOIN "Product" p ON p.id = v."productId" WHERE p."storeId" = s.id) AS variants,
       (SELECT count(*) FROM "ProductCategory" c WHERE c."storeId" = s.id) AS categories,
       (SELECT count(*) FROM "ContentPage" p WHERE p."storeId" = s.id) AS pages,
       (SELECT count(*) FROM "LandingPageSection" b WHERE b."storeId" = s.id) AS sections,
       (SELECT count(*) FROM "ProductImage" i JOIN "Product" p ON p.id = i."productId" WHERE p."storeId" = s.id) AS product_images,
       (SELECT count(*) FROM "CategoryImage" i WHERE i."storeId" = s.id) AS page_and_category_images,
       (SELECT count(*) FROM "ProductVideo" v JOIN "Product" p ON p.id = v."productId" WHERE p."storeId" = s.id) AS product_videos,
       (SELECT count(*) FROM "Promotion" r WHERE r."storeId" = s.id) AS promotions,
       (SELECT count(*) FROM "Order" o WHERE o."storeId" = s.id) AS orders_to_exclude,
       (SELECT count(*) FROM "StoreMembership" m WHERE m."storeId" = s.id) AS memberships_to_exclude,
       (SELECT count(*) FROM "NFCTag" t WHERE t."storeId" = s.id) AS tags_to_exclude
FROM "Store" s
WHERE s."slug" IN ('tapkin', 'kosykin')
ORDER BY s."slug";

SELECT (SELECT count(*) FROM "AssistantWorkspace") AS workspaces_to_review,
       (SELECT count(*) FROM "AssistantResource") AS resources_to_review,
       (SELECT count(*) FROM "AssistantConversation") AS conversations_to_exclude,
       (SELECT count(*) FROM "AssistantSocialConnection") AS social_connections_to_exclude,
       (SELECT count(*) FROM "AssistantSocialEvent") AS social_events_to_exclude;

COMMIT;
