{{ config(
        materialized='ephemeral'
) }}

{#- Day-grain feeder for openaiads_performance_by_ad.
    Ephemeral — see _stg_openaiads_campaigns_insights for why.

    Note: OpenAI rounds spend to cents independently at each aggregation level, so
    SUM(spend) here can differ from the campaign-level total by ~0.01 per day. That
    is a source artifact, not a load bug — do not assert cross-level equality. -#}

{%- set schema_name, table_name = 'openaiads_raw', 'ads_insights' -%}

{%- set exclude_fields = ["_loaded_at"] -%}

{%- set fields = adapter.get_columns_in_relation(source(schema_name, table_name))
                    |map(attribute="name")
                    |reject("in", exclude_fields)
                    |list
                    -%}

SELECT
    {%- for field in fields %}
    "{{ field }}"
    {%- if not loop.last %},{%- endif %}
    {%- endfor %}
FROM {{ source(schema_name, table_name) }}
