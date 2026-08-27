{{ config(
        materialized='ephemeral'
) }}

{#- Day-grain feeder for openaiads_performance_by_ad_group.
    Ephemeral — see _stg_openaiads_campaigns_insights for why. -#}

{%- set schema_name, table_name = 'openaiads_raw', 'ad_groups_insights' -%}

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
