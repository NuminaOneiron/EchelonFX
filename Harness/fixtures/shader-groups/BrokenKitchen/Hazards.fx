/*
 * Hazards.fx -- compiles cleanly on every target, but contains defects that
 * ONLY the harness static analysis detects (the real FX compiler accepts all
 * of these). Expected findings are documented in manifest.json:
 *
 *   NUMERIC-DIV-BY-LITERAL-ZERO      (1.0 / 0)
 *   NUMERIC-LOG-NONPOSITIVE          (log(0.0))
 *   NUMERIC-POW-NEGATIVE-BASE        (pow(-2.0, 0.5))
 *   NUMERIC-NORMALIZE-ZERO-VECTOR    (normalize(float3(0,0,0)))
 *   SEM-MISSING-TEXTURE-SOURCE       (missing_hazard_texture.png)
 *   SEM-INVALID-UNIFORM-SOURCE       (source = "banana")
 *   SEM-INVALID-UI-TYPE              (ui_type = "banana")
 *   SEM-UI-MIN-MAX-INVERTED          (ui_min 1.0 > ui_max 0.0)
 *   PORT-SM4-GATHER                  (tex2DgatherR on SM3/D3D9)
 *   PORT-SM4-BITWISE                 (& on SM3/D3D9)
 */

uniform float BadSource < source = "banana"; >;
uniform float BadUiType < ui_type = "banana"; >;
uniform float MinMaxInverted < ui_min = 1.0; ui_max = 0.0; >;

texture2D texMissing < source = "missing_hazard_texture.png"; >;
texture2D texBack : COLOR;

sampler2D samBack { Texture = texBack; };

float4 HazardPS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD0) : SV_Target
{
	float x = 1.0 / 0;                     // division by literal zero
	float y = log(0.0);                    // log of non-positive literal
	float z = pow(-2.0, 0.5);              // pow with negative literal base
	float3 n = normalize(float3(0, 0, 0)); // normalize of literal zero vector

	float4 g = tex2DgatherR(samBack, texcoord);  // SM4+ intrinsic (D3D9 hazard)
	int bits = 5 & 3;                             // SM4+ bitwise op  (D3D9 hazard)

	float4 color = tex2D(samBack, texcoord);
	color.r += x + y + z + n.x + g.r + bits;
	return saturate(color);
}

void HazardVS(uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD0)
{
	texcoord.x = (id == 2) ? 2.0 : (id == 1) ? 1.0 : 0.0;
	texcoord.y = (id == 2) ? 2.0 : (id == 1) ? 0.0 : 1.0;
	position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

technique Hazards
{
	pass
	{
		VertexShader = HazardVS;
		PixelShader = HazardPS;
	}
}
