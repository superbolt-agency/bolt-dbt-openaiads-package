{{ config(
        materialized='ephemeral'
) }}

{#-
    Day-grain feeder for openaiads_performance_by_campaign.

    Ephemeral: this compiles into a CTE inside the reporting model and persists
    nothing. The sibling packages materialize this layer as an incremental table
    because Fivetran lands the vendor payload across child tables (actions,
    conversions, action values) that must be joined into one row per entity x date,
    over millions of rows. The OpenAI sync (openai_ads_sync.py) already writes one
    clean row per campaign x date and the volume is a few hundred rows, so the
    incremental machinery would cost more than it saves.

    What is left is the raw -> model column contract: drop the load-audit column,
    pass everything else through. If the volume ever grows, switch `base` to
    `+materialized: table` in dbt_project.yml and add back an is_incremental()
    lookback matching the sync's replace window.
-#}

{%- set schema_name, table_name = 'openaiads_raw', 'campaigns_insights' -%}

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
