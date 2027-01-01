--[[Copyright. Built from scratch. Do not redistribute the script/variants of the script
    using any line of codes down below without the permission of SLXCK. Decrypted by ModsPalace - https://mods-palace.carcitysharing.workers.dev]]--

local CSP_VERSION = ac.getPatchVersionCode()

local _l_GR_FOV = {
    {2, 1}, {6, 1}, {12, 2}, {24, 4}, {36, 6},
    {48, 8}, {60, 10}, {72, 12}, {84, 14},
    {96, 16}, {108, 18}, {120, 20},
}

local _l_GRCPP = LUT:new(_l_GR_FOV)
local _l_GR_Lengths

local filter = ac.ColorCorrectionSaturationRgb {
    color = rgb(1,1,1)
}
ac.weatherColorCorrections[#ac.weatherColorCorrections + 1] = filter

local filterhue = ac.ColorCorrectionHue {
    hue = 0,
    saturation = 0,
    brightness = 1
}
ac.weatherColorCorrections[#ac.weatherColorCorrections + 1] = filterhue

local ccm = ac.ColorCorrectionModulationRgb {
    color = rgb(1,1,1)
}
ac.weatherColorCorrections[#ac.weatherColorCorrections + 1] = ccm

local filterfade = ac.ColorCorrectionContrastRgb {
    color = rgb(1,1,1),
    effectRatio = 1
}
ac.weatherColorCorrections[#ac.weatherColorCorrections + 1] = filterfade

local choice = 1
local dynamicExposureBrightness = 1.0

-- Pure Gamma compatibility: older Gamma builds can lack the LCS query.
local LCS = false
if pure and pure.system and type(pure.system.isCSP_LCS) == "function" then
    local ok, value = pcall(pure.system.isCSP_LCS)
    if ok then LCS = value == true end
end
local car = ac.getCar()

local glarePresetLUT = {
    {1, 1, 3, 0, 0, 0.02, 1.70, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0},
    {2, 1, 3, 0.3, 1.01, 0.02, 1.70, 0.01, 0.01, 0.15, 6, 0.25, 0.60, 0, 11, 0, 0},
    {3, 1, 0.04, 0.03, 2, 0.1, 0.005, 0, 0, 1, 6, 0.1, 3, 1, 11, 0, 0},
    {4, 0.5, 0.04, 0.03, 2, 0.1, 0.005, 0, 0, 1, 2, 0.5, 0, 0, 11, 0, 0},
    {5, 1, 0.04, 0.03, 2, 0.1, 0.005, 0, 0, 1, 0, 0, 0, 0, 11, 0, 1}
}

local glareChoice
local glareResult = LUT:new(glarePresetLUT)

local glareShape = 0
local shapeLuminance = 0
local bloomDis = 0
local baseLevBloom = 0
local ghostLum = 0
local ghostHaloLum = 0
local ghostDistortion = 0
local ghostSharpness = 0
local starLuminance = 0
local starStreaks = 0
local starLenght = 0
local starIncline = 0
local starRotation = 0
local starSecond = 0
local anamorphic = 0

function specularShape(choice)
    glareChoice = glareResult:get(choice)
    shapeLuminance = glareChoice[1]
    bloomDis = glareChoice[3]
    baseLevBloom = glareChoice[4]
    ghostLum = glareChoice[5]
    ghostHaloLum = glareChoice[6]
    ghostDistortion = glareChoice[7]
    ghostSharpness = glareChoice[8]
    starLuminance = glareChoice[9]
    starStreaks = glareChoice[10]
    starLenght = glareChoice[11]
    starIncline = glareChoice[12]
    starRotation = glareChoice[13]
    glareShape = glareChoice[14]
    starSecond = glareChoice[15]
    anamorphic = glareChoice[16]
end

local tonemap__custom = {
    values = {
        gLCS = LCS,
        P = 1.0,
        a = 1.5,
        m = 0.10,
        l = 1.2,
        c = 2,
        b = 0,
        gain = 1.28,
        agx_mix = 0.5,
        agx_mix_exp = 0.39,
        agx_slope = 1.0,
        agx_power = 3.35,
        agx_sat = 1.415,
    },

    shader = [[
    #define luminosityFactor float3(0.2126, 0.7152, 0.0722)

    float3 agxDefaultContrastApprox(float3 x) {
        float3 x2 = x * x;
        float3 x4 = x2 * x2;
        return  + 15.5     * x4 * x2
                - 40.14    * x4 * x
                + 31.96    * x4
                - 6.868    * x2 * x
                + 0.4298   * x2
                + 0.1191   * x
                - 0.00232;
    }

    float3 agx(float3 val) {
        float3x3 agx_mat = float3x3(
          0.842479062253094, 0.0423282422610123, 0.0423756549057051,
          0.0784335999999992,  0.878468636469772,  0.0784336,
          0.0792237451477643, 0.0791661274605434, 0.879142973793104);

        float min_ev = -12.47393f;
        float max_ev = 4.026069f;

        val = mul(agx_mat, val);
        val = clamp(log2(val), min_ev, max_ev);
        val = (val - min_ev) / (max_ev - min_ev);
        val = agxDefaultContrastApprox(val);
        return val;
    }

    float3 agxEotf(float3 val) {
        float3x3 agx_mat_inv = float3x3(
          1.19687900512017, -0.0528967574562, -0.0529716355144438,
          -0.0980208811401368, 1.15190312990417, -0.0980434501171241,
          -0.0990297440797205, -0.0989611768448433, 1.15107367264116);
        return mul(agx_mat_inv, val);
    }

    float3 agxLook(float3 val) {
        float luma = dot(val, luminosityFactor);
        float3 offset = float3(0.0, 0.0, 0.0);
        float3 slope = float3(agx_slope, agx_slope, agx_slope);
        float3 power = float3(agx_power, agx_power, agx_power);
        float sat = agx_sat;
        val = pow(max(0, val * slope + offset), power);
        return luma + sat * (val - luma);
    }

    float uchimura(float x) {
        float l0 = ((P - m) * l) / a;
        float L0 = m - m / a;
        float L1 = m + (1.0 - m) / a;
        float S0 = m + l0;
        float S1 = m + a * l0;
        float C2 = (a * P) / (P - S1);
        float CP = -C2 / P;

        float w0 = 1.0 - smoothstep(0.0, m, x);
        float w2 = step(m + l0, x);
        float w1 = 1.0 - w0 - w2;

        float T = m * pow(abs(x / m), c) + b;
        float S = P - (P - S1) * exp(CP * (x - S0));
        float L = m + a * (x - m);

        return T * w0 + L * w1 + S * w2;
    }

    float3 RGB_Uchimura(float3 x){
        if(gLCS) x = pow(max(0, x*1.075), 1.025);
        float luma = saturate(dot(x, luminosityFactor));

        float3 col = agx(x);
        col = agxLook(col);
        col = agxEotf(col);

        x = lerp(x, col, agx_mix * pow(luma, agx_mix_exp));

        x *= gain;
        x = float3(uchimura(x.r), uchimura(x.g), uchimura(x.b));
        return x;
    }

    float3 tonemapping(float3 x){
        return RGB_Uchimura(x);
    }
]]
}

local gamma = 1.5
local brightnessHDR = 1
local sim = ac.getSim()
local cgp2 = 1
local contrast = 0.98
local vignetting = 0.0
local ui = ac.getUI()

local FREE_CAM_BRIGHTNESS_MULT = 1.0

-- Умеренное затемнение только для пресета OvercastClouds.
local OVERCAST_CLOUDS_BRIGHTNESS = 0.65

-- Пониженный контраст облаков только для погоды Sand.
local SAND_CLOUDS2D_CONTRAST = 0.6
local DEFAULT_CLOUDS2D_CONTRAST = 1.0

local function init_tonemapping()
    if CSP_VERSION >= 2349 then
        tonemap__custom.values.P =
            pure.script.ui.getValue("TONEMAPPING__maxDisplayBrightness")

        tonemap__custom.values.a = 1.5

        tonemap__custom.values.m = math.max(
            math.min(
                pure.script.ui.getValue("TONEMAPPING__linearSectionStart"),
                0.3
            ),
            -1.160
        )

        tonemap__custom.values.l = 1.2
        tonemap__custom.values.c =
            pure.script.ui.getValue("TONEMAPPING__black")

        tonemap__custom.values.b =
            pure.script.ui.getValue("TONEMAPPING__pedestal")

        tonemap__custom.values.gain = 1.28
        tonemap__custom.values.agx_mix = 0.5
        tonemap__custom.values.agx_mix_exp = 0.39
        tonemap__custom.values.agx_slope = 1.0
        tonemap__custom.values.agx_power = 3.35
        tonemap__custom.values.agx_sat = 1.415

        tonemap__custom.values.P = math.max(
            tonemap__custom.values.P,
            tonemap__custom.values.m + 0.01
        )

        tonemap__custom.values.l = math.min(
            1 - math.max(0, tonemap__custom.values.m),
            tonemap__custom.values.l
        )

        -- Pure Gamma 1.19 predates the Gamma PP shader system (introduced later).
        -- Register the custom RGB tonemapper only when the installed Pure build exposes it.
        if pure.pp and type(pure.pp.setCustomRGBTonemapping) == "function" then
            pcall(function()
                pure.pp.setCustomRGBTonemapping(tonemap__custom)
            end)
        end
    end

    if sim.isFullscreen == false and pure.system.isHDR() then
        gamma = 1.5 * pure.script.ui.getValue("HDR Contrast Ratio")
        brightnessHDR = math.pow(
            pure.script.ui.getValue("HDR Contrast Ratio"),
            -1
        )
        cgp2 = 0
        contrast = 1
    end

    ac.setPpTonemapGamma(gamma)
    ac.setPpContrast(contrast)
end

if sim.isTripleMode == true then
    vignetting = -100
end

function init_pure_script()

    pure.script.weather.addVariable("refSat", 0)
    pure.script.weather.addVariable("clearBag", 0)
    pure.script.weather.addVariable("overcastCloudsOnly", 0)
    pure.script.weather.addVariable("sandOnly", 0)

    pure.script.weather.setVariable("clearBag", "Clear", 1000)

    local weathers = {
        "OvercastClouds", "Sand", "Dust", "Fog", "Mist", "Haze",
        "LightDrizzle", "Drizzle", "HeavyDrizzle", "LightRain",
        "Rain", "HeavyRain", "Tornado", "Squalls",
        "HeavyThunderstorm", "Thunderstorm", "LightThunderstorm",
        "LightSnow", "Snow", "HeavySnow", "LightSleet",
        "Sleet", "HeavySleet", "Hurricane", "Smoke"
    }

    for _, w in ipairs(weathers) do
        pure.script.weather.setVariable("refSat", w, 0.5)
    end

    pure.script.weather.setVariable("overcastCloudsOnly", "OvercastClouds", 1)
    pure.script.weather.setVariable("sandOnly", "Sand", 1)

    pure.light.setSpectrumAdaption(true)
    pure.light.setVAOAdaption(true)
    pure.light.setLambertGamma(0.4)

    pure.exposure.setCBEMix(0.0)

    pure.script.setVersion(1.9)
    pure.script.setAuthor("SLXCK ©ANXMOIA")
    pure.script.resetSettingsWithNewVersion()

    pure.script.ui.addSliderFloat(
        "TONEMAPPING__maxDisplayBrightness",
        tonemap__custom.values.P,
        0.9,
        1.4
    )

    pure.script.ui.addSliderFloat(
        "TONEMAPPING__linearSectionStart",
        tonemap__custom.values.m,
        0.100,
        0.160
    )

    pure.script.ui.addSliderFloat(
        "TONEMAPPING__black",
        tonemap__custom.values.c,
        1.0,
        2.5
    )

    pure.script.ui.addSliderFloat(
        "TONEMAPPING__pedestal",
        tonemap__custom.values.b,
        -0.020,
        0.030
    )

    pure.script.ui.addText("Special Thanks to C13Automotive")
    pure.script.ui.addText("patreon.com/C13Automotive")
    pure.script.ui.addSeparator()

    if sim.isFullscreen == false and pure.system.isHDR() then
        pure.script.ui.addSliderFloat(
            "HDR Contrast Ratio",
            0.9,
            0.6,
            1.2,
            "adjust contrast"
        )
        pure.script.ui.addSeparator()
    end

    pure.script.ui.addPage("Light")
    pure.script.ui.addText("Camera Settings")

    pure.script.ui.addSliderFloat(
        "exposure target",
        10,
        2,
        40,
        "set higher for exposure gain in dark areas\nset higher for tōge drive"
    )

    pure.script.ui.addSliderFloat(
        "exposure sensitivity",
        2,
        1.0,
        3.0,
        "set lower to balance exposure gain"
    )

    pure.script.ui.addSliderFloat(
        "sunblinding sensitivity",
        1.0,
        -1,
        1.0,
        "sensitivity to sun"
    )

    pure.script.ui.addSliderFloat(
        "dynamic exposure brightness",
        1.0,
        0.0,
        3.0,
        "strength of track brightness balancing; 0 disables it"
    )

    pure.script.ui.addStateFloat("Dynamic Brightness Multiplier", 1.0)
    pure.script.ui.addStateFloat("Final Exposure", 0)

    pure.script.ui.addSliderFloat("twilight sun light", 2, 1, 3)

    pure.script.ui.addCheckbox("depth of field", false, "enable first-person DOF autofocus")
    pure.script.ui.addSliderFloat("depth of field aperture", 4.0, 4.0, 8.0)

    pure.script.ui.addCheckbox("chromatic aberration", false)
    pure.script.ui.addSliderFloat("chromatic aberration strength", 0, 0, 0)
    pure.script.ui.addSliderFloat("vignette", 0.0, 0.0, 0.0)
    pure.script.ui.addSliderFloat("cpl", 1, 0, 1.5)
    pure.script.ui.addSliderFloat("roll", 0, 0, 360)
    pure.script.ui.addSliderFloat("yaw", 0, 0, 360)
    pure.script.ui.addSliderFloat("iridescence", 1, 0, 3)

    pure.script.ui.addSeparator()

    pure.script.ui.addRadioButtons(
        "Glare Shape & Bloom Settings",
        choice,
        "Bloom,Stars,Classic,Retro,Anamorphic"
    )

    pure.script.ui.addSliderFloat("bloom threshold", 0.6, 0.1, 40.0)
    pure.script.ui.addSliderFloat("bloom luminance", 0.5, 0.5, 4.0)
    pure.script.ui.addSliderFloat("night bloom luminance", 1.0, 0.5, 1.5)
    pure.script.ui.addSliderFloat("bloom dispersion", 1.0, 0, 5.0)

    pure.script.ui.addText("Star Settings")

    pure.script.ui.addSliderFloat("shape luminance", 3.0, 0, 3.0)
    pure.script.ui.addSliderFloat("star luminance", 1.0, 0, 10.0)
    pure.script.ui.addSliderFloat("star length", 1.0, 0.1, 50.0)
    pure.script.ui.addSliderFloat("star secondary length", 1.0, 0.01, 5.0)
    pure.script.ui.addSliderFloat("star streaks number", 1.0, 0, 5.0)
    pure.script.ui.addSliderFloat("star incline angle", 1.0, 0, 5.0)
    pure.script.ui.addSliderFloat("star dispersion", 0.0, 0.0, 5.0)
    pure.script.ui.addSliderInteger("force star dispersion", 0.0, 0.0, 1.0)
    pure.script.ui.addSliderInteger("star rotation", 0.0, 0.0, 1.0)
    pure.script.ui.addSliderInteger("ghost sharpness", 0.0, 0.0, 1.0)
    pure.script.ui.addSliderFloat("ghost luminance", 1.0, 0.0, 100.0)

    pure.script.ui.addSeparator()
    pure.script.ui.addText("Fog & Godrays Settings")

    pure.script.ui.addSliderFloat("fog exponent", 1.2, 0.5, 2)
    pure.script.ui.addSliderFloat("fog sun influence", 3.0, 1.0, 4)
    pure.script.ui.addSliderFloat("godrays brightness", 1.0, 0.1, 2)
    pure.script.ui.addSliderFloat("godrays saturation", 1.0, 0.1, 4)
    pure.script.ui.addSliderFloat("godrays attenuation", 1.0, 0, 3)
    pure.script.ui.addSliderFloat("godrays noise", 1.0, 1.0, 30)
    pure.script.ui.addSliderFloat("diffraction ring intensity", 0, 0, 150.0)
    pure.script.ui.addSliderFloat("diffraction ring radius", 0.5, 0.25, 0.5)
    pure.script.ui.addSliderFloat("diffraction ring outer color", 0.5, 0.250, 1.0)
    pure.script.ui.addCheckbox("cinematic godrays", true)

    pure.script.ui.addSeparator()
    pure.script.ui.addText("Tweaks Settings")

    pure.script.ui.addSliderFloat("fresnel gamma", 1.0, 0.25, 1.0, "Extra reflection brightness")
    pure.script.ui.addSliderFloat("car shadow", 1.125, 1, 1.25, "Fix lack of shadow underneath the car")

    pure.script.ui.addPage("Night")
    pure.script.ui.addText("Night-time Settings")

    pure.script.ui.addSliderFloat("night black level", 1.1, 0.750, 1.25)
    pure.script.ui.addSliderFloat("night bounced multiplier", 2.6, 1, 3.5)
    pure.script.ui.addSliderFloat("night emissive multiplier", 1.1, 0.5, 2.5)
    pure.script.ui.addSliderFloat("night displays multiplier", 1.2, 0.50, 4.0)

    pure.script.ui.addText("Stars & Stellar Settings")

    pure.script.ui.addSliderFloat("sun and moon size", 1, 0, 4.0)
    pure.script.ui.addSliderFloat("day stars brightness", 0, 0, 3.0)
    pure.script.ui.addSliderFloat("night stars brightness", 0.010, 0.010, 3.0)
    pure.script.ui.addSliderFloat("night stars saturation", 0.5, 0, 2.0)
    pure.script.ui.addSliderFloat("night stars hue", 0, 0, 120)
    pure.script.ui.addSliderFloat("night saturation", 1.0, -1, 2.0)
    pure.script.ui.addSliderFloat("night temperature", 1.0, 0.800, 2.0)
    pure.script.ui.addSliderFloat("night hue", 1.0, -10, 10.0)

    pure.script.ui.addPage("Colors")
    pure.script.ui.addText("Color Grading & Day-time Settings")

    pure.script.ui.addSliderFloat("color grading", 1.0, 0.3, 1.0, "Overall intensity")
    pure.script.ui.addSliderFloat("overcast colorgrading", -0.8, -1.5, 1.0, "Color grading more visible in cloudy conditions")
    pure.script.ui.addSliderFloat("night color grading", 0.5, 0, 1.0)
    pure.script.ui.addSliderFloat("blockbuster", 0, 0, 0.1)
    pure.script.ui.addSliderFloat("blockbuster temperature", 0, -800, 0)
    pure.script.ui.addCheckbox("static color grading", false, "Used for custom color grading")

    pure.script.ui.addText("Color Correction")

    pure.script.ui.addSliderFloat("red tint", 1.8, 1.0, 3.3, "default\nred tint: 1.0\nblue tint: 1.0\nday sun saturation: 1.5")
    pure.script.ui.addSliderFloat("blue tint", 0.97, 0.9, 1.1, "default\nred tint: 1.0\nblue tint: 1.0\nday sun saturation: 1.5")
    pure.script.ui.addSliderFloat("day overall saturation", 1.0, 0.750, 1.4)
    pure.script.ui.addSliderFloat("day sun saturation", 2.0, 0.25, 2.0, "default\nred tint: 1.0\nblue tint: 1.0\nday sun saturation: 1.5")
    pure.script.ui.addSliderFloat("day sky saturation", 1.0, 1.0, 1.7)
    pure.script.ui.addSliderFloat("day overcast saturation", 0, 0, 0.5)
    pure.script.ui.addSliderFloat("twilight warm/cool ambient", 0.5, 0.1, 1.0)
    pure.script.ui.addCheckbox("extra warm ambient", false)

end

local cloud_shadow
local cloud_shadow_sun
local cloud_shadow_twilight
local badness
local badnessalt
local fog

local occlusion = 0
local mode = 0
local OCrefSat = 1

local center = vec2(0,0)
local size = vec2(1,1)

local starsBright = 10000
local brightness = 1
local emissives = 1
finalEmissives = 1

local dofLastDir = nil
local dofFocusDistance = 20.0
local dofMaxDistance = 300.0
local dofIdleTimer = 0.0

local dofUIEnabled = false
local dofUIAperture = 2.8
local mclick = 0
local mclicktrans = 0

local function updateCockpitDOF(params)

    if not dofUIEnabled then
        params.dofActive = false
        return
    end

    if sim.cameraMode ~= ac.CameraMode.Cockpit then
        params.dofActive = false
        params.dofFocusDistance = dofMaxDistance
        return
    end

    local apertureFNumber = dofUIAperture

    params.dofEnabled = true
    params.dofActive = true
    params.dofApertureFNumber = apertureFNumber

    local dir = vec3()

    if ui.isMouseRightKeyDown == true then
        mclick = 1
    else
        mclick = 0
    end

    local mclickD = mclick - mclicktrans
    mclicktrans = mclicktrans + (mclickD * params.dt * 2)

    local pad1Y = ac.getGamepadAxisValue(1, ac.GamepadAxis.RightThumbY) or 0
    local pad4Y = ac.getGamepadAxisValue(4, ac.GamepadAxis.RightThumbY) or 0
    local looking = math.abs(pad1Y) > 0.25
        or math.abs(pad4Y) > 0.5
        or mclicktrans > 0.9

    if looking then

        dir = ac.getCameraForward()
    end

    if not dir then return end

    if dofLastDir == nil then
        dofLastDir = dir
    end

    local delta = dir - dofLastDir
    local moved = delta:lengthSquared() > 0.00001

    dofLastDir = dir

    if moved then
        dofIdleTimer = 0.0
    else
        dofIdleTimer = dofIdleTimer + (params.dt or 0.0)
    end

    if moved then
        local origin = ac.getCameraPosition()

        if origin then
            local ray = render.createRay(origin, dir, dofMaxDistance)
            local dist = ray:scene(1)

            if dist ~= -1 and dist > 0.1 then
                dofFocusDistance = dist
            else
                dofFocusDistance = dofMaxDistance
            end
        end
    end

    if dofIdleTimer > 0.35
        and math.abs(pad1Y) <= 0.25
        and math.abs(pad4Y) <= 0.5
        and ui.isMouseRightKeyDown == false then

        local t = math.pow(2.0, -3.0 * (params.dt or 0.0))

        dofFocusDistance =
            dofFocusDistance * t
            + dofMaxDistance * (1.0 - t)
    end

    params.dofFocusDistance = dofFocusDistance
end

function update_pure_script(dt)

    init_tonemapping()

    local displays = 2

    dofUIEnabled = pure.script.ui.getValue("depth of field")
    dofUIAperture = pure.script.ui.getValue("depth of field aperture") or dofUIAperture

    center.x = 0.0
    center.y = 0.0

    size.x = 0.30
    size.y = 0.30

    if ac.isInteriorView() then
        center.x = 0
        center.y = 0.05

        size.x = 0.4
        size.y = 0.35

        displays = finalEmissives * 1.25
    end

    ac.setAutoExposureMeasuringArea(center, size)

    starsBright = 100 * pure.mod.night(
        0.12000000476837 * pure.script.ui.getValue("day stars brightness")
    )

    if pure.script.ui.getValue("night stars brightness") > 0.010 then
        pure.config.set("stars.dynamic_adaption", false)
    else
        pure.config.set("stars.dynamic_adaption", 1)
    end

    Pure_set_Stars_brightness(
        starsBright * starsBright * pure.script.ui.getValue("night stars brightness")
    )

    local starsSat = 0.2 * pure.mod.day(
        10 * pure.script.ui.getValue("night stars saturation")
    )

    Pure_set_Stars_saturation(math.min(starsSat, 5))

    OCrefSat = __PURE__get_weather_variable("refSat") * pure.mod.sun(0.5)
    clearBag = __PURE__get_weather_variable("clearBag")

    _l_GR_Lengths = _l_GRCPP:get(pure.camera.getFOV())

    local hue = 0.1 * pure.mod.day(
        1 * pure.script.ui.getValue("night hue")
    )

    local bbT =
        (pure.script.ui.getValue("blockbuster temperature") * pure.mod.sun(0.2))
        * pure.script.ui.getValue("blockbuster") * 10

    ac.setPpColorTemperatureK(
        (6800) * pure.mod.day(1 * pure.script.ui.getValue("night temperature")) + bbT
    )

    ac.setPpHue(hue)
    -- Do not overwrite the gamma/HDR value calculated by init_tonemapping().

    occlusion = pure.camera.getOcclusion()
    badnessalt = math.min(pure.world.getBadness() * 10)

    choice = pure.script.ui.getValue("Glare Shape & Bloom Settings")
    specularShape(choice, glareResult)

    local bloomThreshold = pure.script.ui.getValue("bloom threshold")

    local sunColor = Pure_getColor(COLORS.SUN)
    local sunLuminance = sunColor:getLuminance()

    local dayMod = pure.mod.day(0)
    local sunMod = pure.mod.sun(0)

    local transitionMask = math.saturate(dayMod - sunMod)
    local dawnDampener = math.lerp(1.0, 0.985, transitionMask)

    local overcastFactor = pure.world.getOvercast() or 0
    local rainIntensity = pure.world.getRainFX_Intensity() or 0

    local overcastCloudsOnly = math.saturate(
        __PURE__get_weather_variable("overcastCloudsOnly") or 0
    )

    local sandOnly = math.saturate(
        __PURE__get_weather_variable("sandOnly") or 0
    )

    local freeCamMult = 1.0

    if sim.cameraMode == ac.CameraMode.Free then
        freeCamMult = FREE_CAM_BRIGHTNESS_MULT
    end

    -- YEBIS АВТОЭКСПОЗИЦИЯ

    pure.exposure.yebis.setLimits(0.015, 3.5)

    local yebisSunFactor = math.pow(
        math.max(pure.script.ui.getValue("sunblinding sensitivity"), 0.01),
        2
    )

    local yebisBaseTarget = math.lerp(
        0.28,
        0.42 * yebisSunFactor,
        sunMod
    )

    pure.exposure.yebis.setTarget(
        yebisBaseTarget * dawnDampener * freeCamMult
    )

    pure.exposure.yebis.setAdaptionSpeeds(20, 35)

    camSun = pure.utils.CamFacesSun()

    local sunEXP = math.max(
        pure.mod.dayCurve(
            1 * 1 - 1.3 * pure.world.getOvercast(),
            0,
            0.5
        ) * camSun,
        0
    ) * pure.script.ui.getValue("sunblinding sensitivity")

    brightness = math.max(
        0.1 * pure.mod.sun(2),
        0.015
    )

    -- ДИНАМИЧЕСКАЯ РЕГУЛЯЦИЯ ЯРКОСТИ

    local finalEXP = pure.exposure.getCalculatedValue() or 0.35
    local dynamicStrength = pure.script.ui.getValue("dynamic exposure brightness") or 1.0

    local targetMultiplier = 1.0

    if dynamicStrength > 0.0 then
        if finalEXP < 0.20 then
            local darkBoost = math.min(0.20 / math.max(finalEXP, 0.03), 2.2)
            targetMultiplier = math.lerp(1.0, darkBoost, dynamicStrength * 1.2)
        elseif finalEXP > 0.50 then
            local lightCut = math.max(0.42 / finalEXP, 0.45)
            targetMultiplier = math.lerp(1.0, lightCut, dynamicStrength * 1.0)
        else
            targetMultiplier = math.clamp(0.35 / math.max(finalEXP, 0.05), 0.8, 1.2)
            targetMultiplier = math.lerp(1.0, targetMultiplier, dynamicStrength * 0.4)
        end
    end

    local frameDelta = math.clamp(dt or 0.0, 0.0, 0.1)
    local responseSpeed = 5.0
    local response = 1.0 - math.exp(-responseSpeed * frameDelta)

    dynamicExposureBrightness =
        dynamicExposureBrightness
        + (targetMultiplier - dynamicExposureBrightness) * response

    dynamicExposureBrightness = math.clamp(
        dynamicExposureBrightness,
        0.4,
        2.2
    )

    pure.script.ui.setValue(
        "Dynamic Brightness Multiplier",
        dynamicExposureBrightness
    )

    -- GLARE

    local sunCLerp = math.lerp(0, 1, sunLuminance * 0.01)
    local sGlare = bloomThreshold

    local glare =
        (sGlare * 0.5)
        * (occlusion * pure.mod.day(0.15))
        / math.max(finalEXP, 0.25)

    local finalGlare = math.max(math.lerp(0, glare, 2), 0.9)
    ac.setGlareThreshold(finalGlare)

    local saturation =
        1.330
        * pure.mod.dayCurve(
            1 * pure.mod.day(
                1 * pure.script.ui.getValue("night saturation")
            ),
            (
                1.0 * 1
                * pure.script.ui.getValue("day overall saturation")
            ) * 1
            - (0.10 - pure.script.ui.getValue("day overcast saturation"))
            * pure.world.getOvercast(),
            0.5
        )

    -- ОСНОВНАЯ ЯРКОСТЬ КАДРА

    local overcastCloudsBrightness = 1.0

    if overcastCloudsOnly > 0.5 then
        overcastCloudsBrightness = OVERCAST_CLOUDS_BRIGHTNESS
    end

    local ppBright = 0.115 * freeCamMult * 2.308

    ac.setPpBrightness(
        ppBright
        * dynamicExposureBrightness
        * brightnessHDR
        * overcastCloudsBrightness
    )

    ac.setPpSaturation(saturation)

    pure.script.ui.setValue("Final Exposure", finalEXP)

    -- CLOUDS AND FOG

    cloud_shadow = pure.world.getCloudShadow() * occlusion
    cloud_shadow_sun = cloud_shadow * pure.mod.sun(0)
    cloud_shadow_twilight = cloud_shadow * pure.mod.twilight(0)

    badness = math.pow(
        pure.world.getBadness()
        * pure.mod.twilight(0)
        * occlusion,
        1.5
    )

    fog = math.smootherstep(pure.world.getFog()) * pure.mod.twilight(0) * occlusion
    fog = fog * fog

    -- GODRAYS

    if pure.script.ui.getValue("cinematic godrays") then

        pure.script.tools.handleGodrays(
            pure.mod.dayCurve(0.75, 0.4, 1.5)
            * _l_GR_Lengths[1]
            * pure.script.ui.getValue("godrays brightness"),

            12.5 * (1 - pure.mod.sun(0)),

            pure.mod.dayCurve(1.25, 0.2, 0.35)
            * pure.script.ui.getValue("godrays saturation"),

            pure.mod.sun(0.5) * pure.mod.day(0)
        )

        ac.setGodraysGlareRatio(pure.mod.dayCurve(0.05, 1.1, 0.5))
        ac.setGodraysAngleAttenuation(4.5 * pure.script.ui.getValue("godrays attenuation"))
        ac.setGodraysNoiseMask(0.00 + pure.script.ui.getValue("godrays noise"))
        ac.setGodraysNoiseFrequency(0.10)
        ac.setGodraysDepthMapThreshold(0.99999)

    else

        pure.script.tools.handleGodrays(
            (
                pure.mod.dayCurve(
                    4 * 1 - 10 * pure.world.getFog(),
                    0.4,
                    1.0
                ) * 1
                + 5 * pure.world.getOvercast() * 1
                + 5 * pure.world.getOvercast()
                * pure.mod.twilight(0)
            )
            * _l_GR_Lengths[1]
            * pure.script.ui.getValue("godrays brightness"),

            (12.5 * (1 - pure.mod.sun(0))),

            360,

            pure.mod.sun(1)
            * pure.mod.day(2)
            * pure.script.ui.getValue("godrays saturation"),

            0.1
        )

        ac.setGodraysGlareRatio(pure.mod.dayCurve(0, 0.1, 1.4))
        ac.setGodraysAngleAttenuation(300 * pure.script.ui.getValue("godrays attenuation"))
        ac.setGodraysNoiseMask(0.00 + pure.script.ui.getValue("godrays noise"))
        ac.setGodraysNoiseFrequency(0.10)
        ac.setGodraysDepthMapThreshold(0.999999)

    end

    -- BLOOM

    local bloomG =
        (2 * pure.mod.sun(0.8))
        * pure.mod.day(
            1 * pure.script.ui.getValue("night bloom luminance")
        )

    ac.setGlareBloomLuminanceGamma(bloomG)

    local glareStars = math.max(
        (0.2 - 1 * pure.world.getOvercast())
        * pure.mod.sun(0.002),
        0.002
    )

    ac.setGlareStarFilterThreshold(glareStars)

    -- LIGHTING

    pure.config.set("light.daylight_multiplier", 2.2 * freeCamMult, true)

    local sunHue = 0
    local sunSat = 1
    local sunLev = 0.098000012338161

    pure.config.set("light.sun.hue", sunHue, true)
    pure.config.set("light.sun.saturation", sunSat, true)

    local rawSunLevel = math.max(
        sunLev * 1
        - (0.4 * pure.mod.sun(2.5) * pure.world.getCloudCoverage()),
        0.95
    ) / (brightness * 10)

    pure.config.set(
        "light.sun.level",
        rawSunLevel
        * math.lerp(1.0, 0.97, transitionMask)
        * freeCamMult,
        true
    )

    local dynamicSpeculars = math.lerp(
        16.0,
        1.8,
        math.saturate(overcastFactor * 1.5)
    )

    pure.config.set("light.sun.speculars", dynamicSpeculars, true)

    pure.config.set("light.ambient.hue", 0, true)
    pure.config.set("light.ambient.saturation", 0.42399993538857, true)

    pure.config.set("light.advanced_ambient_lightV2_sun", 1, true)
    pure.config.set("light.advanced_ambient_lightV2_clouds", 1, true)
    pure.config.set("light.advanced_ambient_light_vao_exp", 1, true)

    pure.config.set("light.directional_ambient.level", 1.05 * freeCamMult, true)

    local emissiveMulti =
        pure.mod.day(
            1 * pure.script.ui.getValue("night emissive multiplier")
        ) * 1.25

    local displayMulti =
        pure.mod.day(
            1 * pure.script.ui.getValue("night displays multiplier")
        ) * 1.3

    local bounced = math.min(
        (1.15 / (brightness * 10))
        * pure.mod.day(
            1 * pure.script.ui.getValue("night bounced multiplier")
        ) * 1.35,
        2.5
    )

    emissives = math.clamp(glare, glare, glare)

    finalEmissives =
        math.max(emissives, 1.0)
        * pure.mod.day(
            1 * pure.script.ui.getValue("night bounced multiplier")
        ) * 1.35

    pure.config.set("csp_lights.bounce", bounced, true)
    pure.config.set("csp_lights.emissive", emissiveMulti, true)
    pure.config.set("csp_lights.displays", displayMulti, true)

    pure.config.set("reflections.level", 4.0, true)
    pure.config.set("reflections.saturation", 1.779000043869, true)
    pure.config.set("reflections.emissive_boost", 30, true)

    pure.config.set("vao.amount", 1, true)
    pure.config.set("vao.track_exponent", 0.5, true)
    pure.config.set("vao.dynamic_exponent", 0.334, true)

    pure.config.set("nlp.lowest_ambient", 1, true)
    pure.config.set("nlp.level", 1.05, true)

    pure.config.set("light.sky.hue", 8.6540002822876, true)
    pure.config.set("light.sky.level", 0.82 * freeCamMult, true)
    pure.config.set("light.sky.saturation", 1, true)

    pure.config.set("moon.light", 1.2, true)
    pure.config.set("moon.appearance", 3.4619998931885, true)
    pure.config.set("stars.appearance", 0.12000000476837, false)

    pure.config.set("light.advanced_ambient_light", 0.42 * freeCamMult, true)
    pure.config.set("light.ambient.level", 1.05 * freeCamMult, true)

    pure.config.set("light.distant_ambient.hue", 0, true)
    pure.config.set("light.distant_ambient.saturation", 1, true)
    pure.config.set("light.distant_ambient.level", 1.05, true)

    local black = pure.mod.day(
        1 * pure.script.ui.getValue("night black level")
    )

    -- Avoid accumulating the night multiplier across frames. The base value is
    -- reloaded from the UI by init_tonemapping() every update.

    pure.config.set("shadows.presence", 1, true)

    local cg = math.min(
        1
        - sunCLerp
        * pure.mod.dayCurve(
            0.5 * 1 - 0.4 * pure.world.getCloudShadow(),
            1.0,
            0.5
        ) * 1
        + 0.4
        * pure.world.getCloudShadow()
        * pure.script.ui.getValue("overcast colorgrading"),
        1
    )

    pure.config.set("ui.white_reference_point", 1, true)

    ccm.color.g = math.min(
        1
        - pure.mod.dayCurve(0.035, 0.04, 0.2)
        * pure.script.ui.getValue("red tint"),
        1
    )

    ccm.color.b = pure.script.ui.getValue("blue tint")

    filterfade.color.r =
        1
        + (
            pure.script.ui.getValue("blockbuster")
            * pure.mod.sun(0.5)
        )

    filterfade.color.g =
        1
        + math.pow(
            pure.script.ui.getValue("blockbuster"),
            3.7
        )

    local cpl = math.min(
        (0.35 * pure.mod.sun(3)) * 1
        + 0.45 * pure.world.getOvercast(),
        0.75
    )

    local fakeShadow = 1 * pure.script.ui.getValue("car shadow")
    local fresnel = 1 * pure.script.ui.getValue("fresnel gamma")

    if CSP_VERSION >= 3749 then

        fresnel = 0.9 * pure.script.ui.getValue("fresnel gamma")
        refBoost = 1.3

        pure.camera.setCPL(
            math.min(
                1,
                (cpl * 0.7) * pure.script.ui.getValue("cpl")
            ),
            90 + pure.script.ui.getValue("roll"),
            90 + pure.script.ui.getValue("yaw"),
            1.0 * pure.script.ui.getValue("iridescence")
        )

    else

        pure.camera.setCPL(
            math.min(
                1,
                cpl * pure.script.ui.getValue("cpl")
            ),
            pure.script.ui.getValue("roll"),
            pure.script.ui.getValue("yaw"),
            1.0 * pure.script.ui.getValue("iridescence")
        )

    end

    if pure.script.ui.getValue("static color grading") then
        cg = 1
        cgp2 = 1
    end

    pure.config.set("shaders.sunblinding.iris", 1, true)
    pure.config.set("shaders.sunblinding.cover", 1, true)
    pure.config.set("shaders.sunblinding.blinding", 1, true)

    local slope = math.clamp(
        (cg * 0.5) * pure.script.ui.getValue("color grading"),
        0,
        0.4
    )

    tonemap__custom.values.agx_slope =
        tonemap__custom.values.agx_slope + slope

    tonemap__custom.values.l =
        tonemap__custom.values.l - (slope * 1.6)

    ac.setWeatherFakeShadowOpacity(fakeShadow)

    ac.setPpColorGradingIntensity(
        math.max(
            0.01,
            cg
            * pure.script.ui.getValue("color grading")
            * pure.mod.day(
                1 * pure.script.ui.getValue("night color grading")
            )
        ) * cgp2
    )

    pure.config.set("light.ambient_model_V2", true)

    local rainFXExponent = math.min(
        1,
        pure.world.getRainFX_Intensity() * 5
    )

    local sunFI =
        (2 * pure.mod.sun(0.5)) * 1
        + rainFXExponent * 12
        * pure.mod.sun(0.05 * pure.mod.twilight(0.01))

    local fsA = 1
    local sunF = 1

    local fogS = 0.1 * pure.mod.sun(-1.2)

    local ffogS = math.max(
        fogS * 1 - 0.9 * pure.world.getCloudCoverage(),
        0.05
    )

    local fogA =
        1 * (sunF * 0.7)
        * pure.mod.sun(5 * pure.mod.twilight(13 * pure.mod.day(0)))

    local ffogA = math.max(
        fogA,
        math.max(
            0.20 * pure.mod.sun(4 * pure.mod.twilight(0)),
            0.001
        )
    )

    local ffogAr = math.min(
        (ffogA * 0.85),
        0.75
    ) * math.lerp(1.0, 0.97, transitionMask)

    local clouds2DContrast = DEFAULT_CLOUDS2D_CONTRAST

    if sandOnly > 0.5 then
        clouds2DContrast = SAND_CLOUDS2D_CONTRAST
    end

    pure.config.set("clouds2D.contrast", clouds2DContrast, true)
    pure.config.set("sky.sun_disk.level", 1, true)
    pure.config.set("sky.sun_disk.hue", 0, true)
    pure.config.set("sky.sun_disk.saturation", 1, true)

    local moonSize =
        1.5 * pure.mod.day(
            1 * pure.script.ui.getValue("sun and moon size")
        )

    local sunSize =
        1.5 * pure.script.ui.getValue("sun and moon size")

    ac.setSkySunMoonSizeMultiplier(
        moonSize + sunSize * sunSize * sunSize
    )

    ac.setSkyMoonBaseColor(60 * pure.mod.sun(0.05))
    ac.setFogBacklitExponent(1)

    ac.setFogBacklitMultiplier(
        ffogS
        * fsA
        * (
            pure.script.ui.getValue("fog sun influence")
            * pure.mod.sun(0)
        )
    )

    ac.setFogDensity(ffogAr * math.pow(sunFI, 1))

    ac.setFogExponent(
        math.max(
            (
                0.95 * pure.mod.sun(
                    0.5 * pure.mod.day(2)
                )
            ) * pure.script.ui.getValue("fog exponent"),
            0.55
        )
    )

    ac.setFresnelGamma(fresnel)

    pure.light.setLambertGamma(
        0.4
        * pure.mod.sun(
            1 * pure.script.ui.getValue("twilight sun light")
        )
    )

end

function YEBIS_CALLBACK(params)

    local glareLuminance =
        (1.2 * 1 - 1 * pure.world.getOvercast() * pure.mod.day(0))
        / (
            brightness
            * 10
            * pure.script.ui.getValue("bloom luminance")
        )

    callbackBloom = glareLuminance

    params.glareShape = glareShape
    params.glareShapeBloomLuminance = callbackBloom

    params.glareShapeLuminance =
        shapeLuminance
        * pure.script.ui.getValue("shape luminance")

    params.glareShapeBloomDispersion =
        bloomDis
        * pure.script.ui.getValue("bloom dispersion")

    params.glareShapeBloomDispersionBaseLevel = baseLevBloom

    params.glareShapeGhostLuminance =
        ghostLum
        * pure.script.ui.getValue("ghost luminance")

    params.glareShapeGhostSharpeness =
        ghostSharpness
        * pure.script.ui.getValue("ghost sharpness")

    params.glareShapeStarLuminance =
        starLuminance
        * pure.script.ui.getValue("star luminance")

    params.glareShapeStarLength =
        starLenght
        * pure.script.ui.getValue("star length")

    params.glareShapeStarInclinationAngle =
        pure.script.ui.getValue("star incline angle")

    params.glareShapeStarRotation =
        pure.script.ui.getValue("star rotation")

    params.glareShapeStarSecondaryLength =
        starLenght
        * pure.script.ui.getValue("star secondary length")

    params.glareShapeStarDispersion =
        pure.script.ui.getValue("star dispersion")

    params.glareShapeStarForceDispersion =
        pure.script.ui.getValue("force star dispersion")

    params.glareAnamorphic = anamorphic
    params.vignetteStrength = 0.0

    params.godraysDiffractionRadius =
        pure.script.ui.getValue("diffraction ring radius")

    params.godraysDiffractionRing =
        pure.script.ui.getValue("diffraction ring intensity")

    params.godraysDiffractionRingOuterColor =
        rgbm(
            pure.script.ui.getValue("diffraction ring outer color"),
            0.2,
            0.03
        )

    params.godraysDiffractionRingSpectrumOrder = 0.1

    params.chromaticAberrationEnabled = 0
    params.chromaticAberrationActive = 0
    params.chromaticAberrationLateralDisplacement = vec2(0, 0)

    if ac.isInteriorView() then

        updateCockpitDOF(params)

        params.dofApertureType = 0
        params.dofApertureFrontLevels = 1

    else

        params.dofApertureType = 7
        params.dofApertureFrontLevels = -1

    end

    if anamorphic == 1 then
        params.glareAnamorphic = true
    else
        params.glareAnamorphic = false
    end

    return false
end

ac.onPostProcessing(YEBIS_CALLBACK)