{{ config (
    alias = target.database + '_openaiads_performance_by_campaign',
    materialized = 'incremental',
    unique_key = 'unique_key',
    incremental_strategy = 'delete+insert',
    on_schema_change = 'append_new_columns'
)}}

{#-
    Campaign performance, all date granularities in one table.

    Reads the ephemeral day-grain feeder (inlined as a CTE), applies currency
    conversion, adds date parts, rolls up day/week/month/quarter/year, and joins
    campaign metadata from the raw history table. Same shape as
    tiktok_performance_by_campaign.

    Column list is introspected from the SOURCE, not from ref(_stg_...): the feeder
    is ephemeral, so it has no relation in the warehouse to introspect.

    METRIC NOTE: `conversions` is the campaign's configured conversion event, NOT
    purchases. Both live accounts optimize "Item Added" (add to cart), and GA4
    attributes 0 purchases to this traffic. There is no revenue field in the OpenAI
    API. Do not alias conversions to purchases downstream. See the package README.
-#}

{%- set currency_fields = [
    "spend"
]
-%}

{%- set date_granularity_list = ['day','week','month','quarter','year'] -%}
{%- set exclude_fields = ['date','day','week','month','quarter','year'] -%}
{%- set dimensions = ['campaign_id'] -%}
{%- set stg_fields = adapter.get_columns_in_relation(source('openaiads_raw','campaigns_insights'))
                    |map(attribute="name")
                    |reject("in",["_loaded_at"])
                    |list
                    -%}
{%- set measures = stg_fields|reject("in",exclude_fields)|reject("in",dimensions)|list -%}

WITH
    {% if var('currency') != 'USD' -%}
    currency AS
    (SELECT DISTINCT date, "{{ var('currency') }}" as raw_rate,
        LAG(raw_rate) ignore nulls over (order by date) as exchange_rate
    FROM utilities.dates
    LEFT JOIN utilities.currency USING(date)
    WHERE date <= current_date),
    {%- endif -%}

    {%- set exchange_rate = 1 if var('currency') == 'USD' else 'exchange_rate' %}

    insights AS
    (SELECT
        {%- for field in stg_fields %}
        {%- if field in currency_fields %}
        "{{ field }}"::float/{{ exchange_rate }} as "{{ field }}"
        {%- else %}
        "{{ field }}"
        {%- endif -%}
        {%- if not loop.last %},{%- endif %}
        {%- endfor %}
    FROM {{ ref('_stg_openaiads_campaigns_insights') }}
    {%- if var('currency') != 'USD' %}
    LEFT JOIN currency USING(date)
    {%- endif %}
    {% if is_incremental() -%}
    -- Reprocess whole periods from the start of the year containing (max date - 30d)
    -- so the week/month/quarter/year roll-ups stay complete; older data is stable.
    -- 30d matches the sync's default replace window (DEFAULT_DAYS in
    -- openai_ads_sync.py) -- widen both together if that window grows.
    -- Reads max(date) from this model, not from the feeder: the feeder is ephemeral.
    -- Run --full-refresh periodically to refresh campaign names on historical rows.
    WHERE date >= date_trunc('year', (select dateadd(day,-30,max(date)) from {{ this }}))::date
    {%- endif %}
    ),

    insights_stg AS
    (SELECT *,
        {{ get_date_parts('date') }}
    FROM insights),

    {%- for date_granularity in date_granularity_list %}
    performance_{{date_granularity}} AS
    (SELECT
        '{{date_granularity}}' as date_granularity,
        {{date_granularity}} as date,
        {%- for dimension in dimensions %}
        {{ dimension }},
        {%-  endfor %}
        {% for measure in measures -%}
        COALESCE(SUM("{{ measure }}"),0) as "{{ measure }}"
        {%- if not loop.last %},{%- endif %}
        {% endfor %}
    FROM insights_stg
    GROUP BY {{ range(1, dimensions|length +2 +1)|list|join(',') }}),
    {%- endfor %}

    {#- campaign metadata. The sync upserts one current row per id, so no
        latest-version filter is needed (unlike the Fivetran *_history tables). -#}
    campaigns AS
    (SELECT campaign_id,
        name as campaign_name,
        status as campaign_status,
        bidding_type as campaign_bidding_type,
        daily_spend_limit_micros/1000000.0 as campaign_daily_budget
    FROM {{ source('openaiads_raw', 'campaigns') }})

SELECT *,
    {{ get_openaiads_default_campaign_types('campaign_name')}},
    md5(
        coalesce(date_granularity,'')||'|'||
        coalesce(date::varchar,'')||'|'||
        coalesce(campaign_id::varchar,'')
    ) as unique_key
FROM
    ({% for date_granularity in date_granularity_list -%}
    SELECT *
    FROM performance_{{date_granularity}}
    {% if not loop.last %}UNION ALL
    {% endif %}

    {%- endfor %}
    )
LEFT JOIN campaigns USING(campaign_id)
