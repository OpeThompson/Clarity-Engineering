WITH COPD_Index AS (
    -- First COPD Admission per Patient (Index Admission)
    SELECT *
    FROM (
        SELECT
            p.PAT_ID,
            mrn.PAT_MRN,
            ha.PRIM_ENC_CSN_ID AS INDEX_ENC_CSN_ID,
            ha.ADM_DATE_TIME AS INDEX_ADM_DATE,
            ha.DISCH_DATE_TIME AS INDEX_DISCH_DATE,
            edg.CURRENT_ICD10_LIST AS INDEX_ICD10_CODE,
            edg.DX_NAME AS INDEX_DIAGNOSIS,
            ROW_NUMBER() OVER (PARTITION BY p.PAT_ID ORDER BY ha.ADM_DATE_TIME) AS rn
        FROM HSP_ACCOUNT ha
        JOIN HSP_ADMIT_DIAG ad
            ON ha.PRIM_ENC_CSN_ID = ad.PAT_ENC_CSN_ID
        JOIN HSP_ACCT_PAT_MRN mrn
            ON ha.HSP_ACCOUNT_ID = mrn.HSP_ACCOUNT_ID
        JOIN CLARITY_EDG edg
            ON ad.DX_ID = edg.DX_ID
        JOIN PATIENT p
            ON ha.PAT_ID = p.PAT_ID
        WHERE ha.ACCT_BASECLS_HA_C = '1'
          AND (
                edg.CURRENT_ICD10_LIST LIKE 'J41%' OR
                edg.CURRENT_ICD10_LIST LIKE 'J42%' OR
                edg.CURRENT_ICD10_LIST LIKE 'J43%' OR
                edg.CURRENT_ICD10_LIST LIKE 'J44%'
              )
    ) ranked
    WHERE rn = 1
),
All_Admissions AS (
    -- Deduplicate by clinical encounter
    SELECT
        p.PAT_ID,
        mrn.PAT_MRN,
        ha.PRIM_ENC_CSN_ID,
        MIN(ha.HSP_ACCOUNT_ID) AS ANY_HSP_ACCOUNT_ID,
        ha.ADM_DATE_TIME,
        ha.DISCH_DATE_TIME
    FROM HSP_ACCOUNT ha
    JOIN HSP_ACCT_PAT_MRN mrn
        ON ha.HSP_ACCOUNT_ID = mrn.HSP_ACCOUNT_ID
    JOIN PATIENT p
        ON ha.PAT_ID = p.PAT_ID
    WHERE ha.ACCT_BASECLS_HA_C = '1'
    GROUP BY p.PAT_ID, mrn.PAT_MRN, ha.PRIM_ENC_CSN_ID, ha.ADM_DATE_TIME, ha.DISCH_DATE_TIME
),
Readmissions AS (
    -- Rank and compute LOS + Days to Readmit
    SELECT
        idx.PAT_ID,
        idx.PAT_MRN,
        idx.INDEX_ADM_DATE,
        idx.INDEX_DISCH_DATE,
        adm.PRIM_ENC_CSN_ID AS READMIT_ENC_CSN_ID,
        adm.ANY_HSP_ACCOUNT_ID,
        adm.ADM_DATE_TIME AS READMIT_ADM_DATE,
        adm.DISCH_DATE_TIME AS READMIT_DISCH_DATE,
        DATEDIFF(DAY, adm.ADM_DATE_TIME, adm.DISCH_DATE_TIME) AS READMIT_LOS_DAYS,
        DATEDIFF(DAY, idx.INDEX_DISCH_DATE, adm.ADM_DATE_TIME) AS DAYS_TO_READMIT,
        ROW_NUMBER() OVER (PARTITION BY idx.PAT_ID ORDER BY adm.ADM_DATE_TIME) AS rn
    FROM COPD_Index idx
    JOIN All_Admissions adm
        ON idx.PAT_ID = adm.PAT_ID
       AND adm.ADM_DATE_TIME > idx.INDEX_DISCH_DATE
),
Readmission_Counts AS (
    -- Count total readmissions within 60/90 days
    SELECT
        PAT_ID,
        COUNT(CASE WHEN DAYS_TO_READMIT <= 60 THEN 1 END) AS TOTAL_WITHIN_60,
        COUNT(CASE WHEN DAYS_TO_READMIT <= 90 THEN 1 END) AS TOTAL_WITHIN_90
    FROM Readmissions
    GROUP BY PAT_ID
),
RaceConcat AS (
    -- Concatenate race codes and names per patient
    SELECT
        pr.PAT_ID,
        STRING_AGG(CAST(pr.PATIENT_RACE_C AS VARCHAR), ', ') AS RACE_CODES,
        STRING_AGG(COALESCE(zr.NAME, 'Unknown'), ', ') AS RACE_NAMES
    FROM PATIENT_RACE pr
    LEFT JOIN ZC_PATIENT_RACE zr
        ON pr.PATIENT_RACE_C = zr.PATIENT_RACE_C
    GROUP BY pr.PAT_ID
),
COPD_Orders AS (
    -- First COPD Pathway / RT Navigator / Bronchodilator Protocol order per patient
    SELECT
        op.PAT_ID,
        MIN(op.ORDERING_DATE) AS FIRST_ORDER_DATE,
        MIN(eap.PROC_NAME) AS SAMPLE_PROC_NAME
    FROM ORDER_PROC op
    JOIN CLARITY_EAP eap
        ON op.PROC_ID = eap.PROC_ID
    WHERE eap.PROC_NAME LIKE '%COPD Pathway%'
       OR eap.PROC_NAME LIKE '%RT Navigator%'
       OR eap.PROC_NAME LIKE '%bronchodilator protocol%'
    GROUP BY op.PAT_ID
)
SELECT
    ci.PAT_ID,
    ci.PAT_MRN,

    -- Demographics (with case for sex and both race code + name)
    DATEDIFF(YEAR, p.BIRTH_DATE, ci.INDEX_ADM_DATE) AS AGE_AT_INDEX,
    CASE 
        WHEN p.SEX_C = 1 THEN 'Female'
        WHEN p.SEX_C = 2 THEN 'Male'
        WHEN p.SEX_C = 3 THEN 'Unknown'
        WHEN p.SEX_C = 950 THEN 'Nonbinary'
        WHEN p.SEX_C = 951 THEN 'X'
        WHEN p.SEX_C = 999 THEN 'Other'
        ELSE 'Unknown'
    END AS SEX,
    rc.RACE_CODES,
    rc.RACE_NAMES,

    -- Vitals and BMI from index encounter
    pe.HEIGHT,
    pe.WEIGHT,
    pe.BMI,
    pe.BP_SYSTOLIC,
    pe.BP_DIASTOLIC,
    pe.TEMPERATURE,
    pe.PULSE,
    pe.RESPIRATIONS,
    pe2.PHYS_SPO2 AS OXYGEN_SAT,
    pe2.SMOKING_STATUS_C AS TOBACCO_STATUS,

    -- COPD Pathway order info
    co.FIRST_ORDER_DATE AS FIRST_COPD_PATHWAY_ORDER_DATE,
    co.SAMPLE_PROC_NAME AS SAMPLE_COPD_PATHWAY_PROC,

    -- Index admission and LOS
    ci.INDEX_ADM_DATE,
    ci.INDEX_DISCH_DATE,
    DATEDIFF(DAY, ci.INDEX_ADM_DATE, ci.INDEX_DISCH_DATE) AS INDEX_LOS_DAYS,
    ci.INDEX_ICD10_CODE,
    ci.INDEX_DIAGNOSIS,

    -- First readmission
    MAX(CASE WHEN r.rn = 1 THEN r.READMIT_ENC_CSN_ID END) AS READMIT1_ENC_ID,
    MAX(CASE WHEN r.rn = 1 THEN r.READMIT_ADM_DATE END) AS READMIT1_ADM_DATE,
    MAX(CASE WHEN r.rn = 1 THEN r.READMIT_DISCH_DATE END) AS READMIT1_DISCH_DATE,
    MAX(CASE WHEN r.rn = 1 THEN r.READMIT_LOS_DAYS END) AS READMIT1_LOS_DAYS,
    MAX(CASE WHEN r.rn = 1 THEN r.DAYS_TO_READMIT END) AS READMIT1_DAYS,
    MAX(CASE WHEN r.rn = 1 AND r.DAYS_TO_READMIT <= 60 THEN 1 ELSE 0 END) AS READMIT1_WITHIN_60,
    MAX(CASE WHEN r.rn = 1 AND r.DAYS_TO_READMIT <= 90 THEN 1 ELSE 0 END) AS READMIT1_WITHIN_90,

    -- Second readmission
    MAX(CASE WHEN r.rn = 2 THEN r.READMIT_ENC_CSN_ID END) AS READMIT2_ENC_ID,
    MAX(CASE WHEN r.rn = 2 THEN r.READMIT_ADM_DATE END) AS READMIT2_ADM_DATE,
    MAX(CASE WHEN r.rn = 2 THEN r.READMIT_DISCH_DATE END) AS READMIT2_DISCH_DATE,
    MAX(CASE WHEN r.rn = 2 THEN r.READMIT_LOS_DAYS END) AS READMIT2_LOS_DAYS,
    MAX(CASE WHEN r.rn = 2 THEN r.DAYS_TO_READMIT END) AS READMIT2_DAYS,
    MAX(CASE WHEN r.rn = 2 AND r.DAYS_TO_READMIT <= 60 THEN 1 ELSE 0 END) AS READMIT2_WITHIN_60,
    MAX(CASE WHEN r.rn = 2 AND r.DAYS_TO_READMIT <= 90 THEN 1 ELSE 0 END) AS READMIT2_WITHIN_90,

    -- Third readmission
    MAX(CASE WHEN r.rn = 3 THEN r.READMIT_ENC_CSN_ID END) AS READMIT3_ENC_ID,
    MAX(CASE WHEN r.rn = 3 THEN r.READMIT_ADM_DATE END) AS READMIT3_ADM_DATE,
    MAX(CASE WHEN r.rn = 3 THEN r.READMIT_DISCH_DATE END) AS READMIT3_DISCH_DATE,
    MAX(CASE WHEN r.rn = 3 THEN r.READMIT_LOS_DAYS END) AS READMIT3_LOS_DAYS,
    MAX(CASE WHEN r.rn = 3 THEN r.DAYS_TO_READMIT END) AS READMIT3_DAYS,
    MAX(CASE WHEN r.rn = 3 AND r.DAYS_TO_READMIT <= 60 THEN 1 ELSE 0 END) AS READMIT3_WITHIN_60,
    MAX(CASE WHEN r.rn = 3 AND r.DAYS_TO_READMIT <= 90 THEN 1 ELSE 0 END) AS READMIT3_WITHIN_90,

    -- Total readmission counts (all)
    COALESCE(rcount.TOTAL_WITHIN_60, 0) AS TOTAL_READMIT_WITHIN_60,
    COALESCE(rcount.TOTAL_WITHIN_90, 0) AS TOTAL_READMIT_WITHIN_90

FROM COPD_Index ci
JOIN PATIENT p ON ci.PAT_ID = p.PAT_ID
LEFT JOIN PAT_ENC pe ON ci.INDEX_ENC_CSN_ID = pe.PAT_ENC_CSN_ID
LEFT JOIN PAT_ENC_2 pe2 ON ci.INDEX_ENC_CSN_ID = pe2.PAT_ENC_CSN_ID
LEFT JOIN RaceConcat rc ON ci.PAT_ID = rc.PAT_ID
LEFT JOIN COPD_Orders co ON ci.PAT_ID = co.PAT_ID
LEFT JOIN Readmissions r ON ci.PAT_ID = r.PAT_ID
LEFT JOIN Readmission_Counts rcount ON ci.PAT_ID = rcount.PAT_ID
GROUP BY
    ci.PAT_ID, ci.PAT_MRN,
    p.BIRTH_DATE, p.SEX_C,
    rc.RACE_CODES, rc.RACE_NAMES,
    pe.HEIGHT, pe.WEIGHT, pe.BMI, pe.BP_SYSTOLIC, pe.BP_DIASTOLIC,
    pe.TEMPERATURE, pe.PULSE, pe.RESPIRATIONS, pe2.PHYS_SPO2, pe2.SMOKING_STATUS_C,
    co.FIRST_ORDER_DATE, co.SAMPLE_PROC_NAME,
    ci.INDEX_ADM_DATE, ci.INDEX_DISCH_DATE, ci.INDEX_ICD10_CODE, ci.INDEX_DIAGNOSIS,
    rcount.TOTAL_WITHIN_60, rcount.TOTAL_WITHIN_90
ORDER BY ci.PAT_ID;