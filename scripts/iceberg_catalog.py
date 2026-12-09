"""
Shared PyIceberg connection to the Apache Polaris REST catalog.

Used by create_iceberg.py and verify_iceberg_writes.py. These scripts run
on the Docker host, so they reach Silo/Polaris via localhost rather than
HOST_IP. HOST_IP is the address remote systems (Teradata) use, and it isn't
necessarily reachable from the host itself (e.g. WSL2 NAT hairpinning).

Environment variables:
    MINIO_ROOT_USER            Silo access key              (default: minioadmin)
    MINIO_ROOT_PASSWORD        Silo secret key              (default: minioadmin)
    MINIO_API_PORT             Silo API port                (default: 9000)
    POLARIS_PORT               Polaris REST API port         (default: 8181)
    POLARIS_CATALOG_NAME       Polaris catalog name          (default: lakehouse_catalog)
    POLARIS_SERVICE_CLIENT_ID  OAuth2 client id              (default: pyiceberg_service)
    POLARIS_SERVICE_CLIENT_SECRET  OAuth2 client secret      (default: pyiceberg_secret)
"""

import os

from pyiceberg.catalog import Catalog, load_catalog

MINIO_USER    = os.getenv("MINIO_ROOT_USER",              "minioadmin")
MINIO_PASS    = os.getenv("MINIO_ROOT_PASSWORD",          "minioadmin")
MINIO_PORT    = os.getenv("MINIO_API_PORT",               "9000")
POLARIS_PORT  = os.getenv("POLARIS_PORT",                 "8181")
CATALOG_NAME  = os.getenv("POLARIS_CATALOG_NAME",         "lakehouse_catalog")
CLIENT_ID     = os.getenv("POLARIS_SERVICE_CLIENT_ID",    "pyiceberg_service")
CLIENT_SECRET = os.getenv("POLARIS_SERVICE_CLIENT_SECRET","pyiceberg_secret")


def get_catalog() -> Catalog:
    # Credential vending is not configured for local Silo (STS not enabled),
    # so we provide Silo credentials directly to PyIceberg alongside the
    # Polaris REST endpoint. Polaris handles metadata; PyIceberg accesses
    # Silo directly for the actual data files.
    return load_catalog(
        "polaris",
        **{
            "type":                         "rest",
            "uri":                          f"http://localhost:{POLARIS_PORT}/api/catalog",
            "warehouse":                    CATALOG_NAME,
            "credential":                   f"{CLIENT_ID}:{CLIENT_SECRET}",
            "scope":                        "PRINCIPAL_ROLE:ALL",
            "oauth2-server-uri":            f"http://localhost:{POLARIS_PORT}/api/catalog/v1/oauth/tokens",
            "header.Polaris-Realm":         "default-realm",
            # Direct Silo access (no credential vending)
            "s3.endpoint":                  f"http://localhost:{MINIO_PORT}",
            "s3.access-key-id":             MINIO_USER,
            "s3.secret-access-key":         MINIO_PASS,
            "s3.path-style-access":         "true",
            "s3.ssl-enabled":               "false",
        },
    )
