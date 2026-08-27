{{ config (
    alias = target.database + '_openaiads_performance_by_ad',
    materialized = 'incremental',
    unique_key = 'unique_key',
    incremental_strategy = 'delete+insert',
    on_schema_change = 'append_new_columns'
)}}

{#-
    Ad performance, all date granularities in one table.
    See openaiads_performance_by_campaign for the metric note on `conversions`.

    Cross-level spend can differ from the campaign model by ~0.01/day: OpenAI rounds
    to cents at each aggregation level. Source artifact, not a load bug.
-#}

{%- set currency_fields = [
    "spend"
]
-%}

{%- set date_granularity_list = ['day','week','month','quarter','year'] -%}
{%- set exclude_fields = ['date','day','week','month','quarter','year'] -%}
{%- set dimensions = ['campaign_id','ad_group_id','ad_id'] -%}
{%- set stg_fields = adapter.get_columns_in_relation(source('openaiads_raw','ads_insights'))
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
    FROM {{ ref('_stg_openaiads_ads_insights') }}
    {%- if var('currency') != 'USD' %}
    LEFT JOIN currency USING(date)
    {%- endif %}
    {% if is_incremental() -%}
    -- Reads max(date) from this model, not from the feeder: the feeder is ephemeral.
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

    campaigns AS
    (SELECT campaign_id,
        name as campaign_name,
        status as campaign_status
    FROM {{ source('openaiads_raw', 'campaigns') }}),

    ad_groups AS
    (SELECT ad_group_id,
        name as ad_group_name,
        status as ad_group_status
    FROM {{ source('openaiads_raw', 'ad_groups') }}),

    ads AS
    (SELECT ad_id,
        name as ad_name,
        status as ad_status,
        review_status as ad_review_status,
        creative_type,
        creative_title,
        creative_body,
        creative_target_url
    FROM {{ source('openaiads_raw', 'ads') }})

SELECT *,
    {{ get_openaiads_default_campaign_types('campaign_name')}},
    md5(
        coalesce(date_granularity,'')||'|'||
        coalesce(date::varchar,'')||'|'||
        coalesce(campaign_id::varchar,'')||'|'||
        coalesce(ad_group_id::varchar,'')||'|'||
        coalesce(ad_id::varchar,'')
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
LEFT JOIN ad_groups USING(ad_group_id)
LEFT JOIN ads USING(ad_id)
