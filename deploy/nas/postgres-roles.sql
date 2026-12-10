\set ON_ERROR_STOP on
\getenv tapkin_password TAPKIN_PASSWORD
\getenv kosykin_password KOSYKIN_PASSWORD
\getenv assistant_password ASSISTANT_PASSWORD

SELECT format('CREATE ROLE %I LOGIN', role_name)
FROM (VALUES ('nas_tapkin'), ('nas_kosykin'), ('nas_assistant')) AS roles(role_name)
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = role_name)
\gexec

ALTER ROLE nas_tapkin PASSWORD :'tapkin_password';
ALTER ROLE nas_kosykin PASSWORD :'kosykin_password';
ALTER ROLE nas_assistant PASSWORD :'assistant_password';

SELECT format('CREATE DATABASE %I OWNER %I', role_name, role_name)
FROM (VALUES ('nas_tapkin'), ('nas_kosykin'), ('nas_assistant')) AS roles(role_name)
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = role_name)
\gexec

REVOKE CONNECT, TEMPORARY ON DATABASE nas_tapkin, nas_kosykin, nas_assistant FROM PUBLIC;
