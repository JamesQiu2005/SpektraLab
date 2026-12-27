// Encoded ProPhoto Layer 2, ported from Canvas/Shaders.metal. Film input and
// common output use UNORM16 boundaries; decoded-source input preserves float
// headroom until grading reaches that output boundary.
layout(local_size_x=256) in;
#ifdef SPK_FLOAT_SOURCE
layout(binding=0,std430) readonly buffer Input { float v[]; } src;
#else
layout(binding=0,std430) readonly buffer Input { uint v[]; } src;
#endif
layout(binding=1,std430) readonly buffer Uniforms { float v[]; } u;
layout(binding=2,std430) readonly buffer Curves { float v[]; } curves;
layout(binding=3,std430) readonly buffer Meta { uint v[]; } m;
layout(binding=4,std430) writeonly buffer Output { float v[]; } dst;
uint index1D() { return gl_GlobalInvocationID.y*(gl_NumWorkGroups.x*gl_WorkGroupSize.x)+gl_GlobalInvocationID.x; }
#ifdef SPK_DI_VIEW
layout(binding=5,std430) readonly buffer Table { float value[]; } lut;
float sample_table(uvec3 p,uint channel) { return lut.value[((p.z*m.v[3]+p.y)*m.v[3]+p.x)*3u+channel]; }
vec3 di_view(vec3 codes) {
    uint n=m.v[3];
    precise vec3 p=codes*float(n-1u);
    uvec3 lo=uvec3(floor(p)),hi=min(lo+uvec3(1),uvec3(n-1u));
    precise vec3 f=p-vec3(lo),v;
    for(uint c=0u;c<3u;++c) {
        precise float z00=sample_table(lo,c)*(1.0-f.x)+sample_table(uvec3(hi.x,lo.y,lo.z),c)*f.x;
        precise float z01=sample_table(uvec3(lo.x,hi.y,lo.z),c)*(1.0-f.x)+sample_table(uvec3(hi.x,hi.y,lo.z),c)*f.x;
        precise float z10=sample_table(uvec3(lo.x,lo.y,hi.z),c)*(1.0-f.x)+sample_table(uvec3(hi.x,lo.y,hi.z),c)*f.x;
        precise float z11=sample_table(uvec3(lo.x,hi.y,hi.z),c)*(1.0-f.x)+sample_table(hi,c)*f.x;
        v[c]=(z00*(1.0-f.y)+z01*f.y)*(1.0-f.z)+(z10*(1.0-f.y)+z11*f.y)*f.z;
    }
    return v;
}
#endif
float luma(vec3 c) { return dot(c,vec3(0.2126,0.7152,0.0722)); }
float tone(float v) { return v<=u.v[12] ? 0.5*v/u.v[12] : 0.5+0.5*(v-u.v[12])/(1.0-u.v[12]); }
float curve(float v,uint row) {
    float x=clamp(v,0.0,1.0)*255.0; uint i=uint(floor(x));
    return mix(curves.v[row*256u+i],curves.v[row*256u+min(i+1u,255u)],fract(x));
}
vec3 triple(uint i) { return vec3(u.v[i],u.v[i+1u],u.v[i+2u]); }
// Mac 2.5 Layer 2. HSL adjustments interpolate in the opponent plane,
// preserving Rec. 709 luma during rotation and desaturation.
vec3 colorTools(vec3 c, inout float l) {
    if (u.v[32]!=0.0) {
        float mx=max(c.r,max(c.g,c.b)), mn=min(c.r,min(c.g,c.b));
        float sat=mx>1e-4 ? clamp((mx-mn)/mx,0.0,1.0) : 0.0;
        c=l+(c-l)*max(1.0+u.v[32]*(1.0-sat),0.0);
    }
    if (u.v[33]!=0.0) {
        vec2 p=vec2(c.r-0.5*(c.g+c.b),0.8660254*(c.g-c.b));
        float chroma=length(p);
        if (chroma>1e-6) {
            const float center[9]=float[9](0.,30.,60.,120.,180.,240.,270.,300.,360.);
            float h=mod(degrees(atan(p.y,p.x))+360.0,360.0);
            int i=0;
            for (int j=1;j<8;j++) if (h>=center[j]) i=j;
            vec3 delta=mix(triple(uint(35+3*i)),triple(uint(35+3*((i+1)%8))),smoothstep(center[i],center[i+1],h));
            float cs=cos(delta.x),sn=sin(delta.x);
            p=mat2(cs,sn,-sn,cs)*p*(1.0+delta.y);
            float q=p.y/0.8660254, s=-2.0*0.2126*p.x-(0.7152-0.0722)*q;
            c=l+vec3(p.x+0.5*s,0.5*(s+q),0.5*(s-q));
            c*=1.0+0.5*delta.z*smoothstep(0.0,0.2,chroma);
        }
    }
    if (u.v[34]!=0.0) c+=vec3(dot(c,triple(59u)),dot(c,triple(62u)),dot(c,triple(65u)));
    l=luma(c);
    return c;
}
vec3 cubeAt(ivec3 p,int n) {
    int i=1280+3*(p.x+n*(p.y+n*p.z));
    return vec3(curves.v[i],curves.v[i+1],curves.v[i+2]);
}
vec3 cubeGrade(vec3 c) {
    int n=int(u.v[68]);
    vec3 k=clamp(c,0.,1.), p=k*float(n-1), f=fract(p);
    ivec3 a=ivec3(p), b=min(a+1,ivec3(n-1));
    vec3 x00=mix(cubeAt(a,n),cubeAt(ivec3(b.x,a.yz),n),f.x);
    vec3 x10=mix(cubeAt(ivec3(a.x,b.y,a.z),n),cubeAt(ivec3(b.xy,a.z),n),f.x);
    vec3 x01=mix(cubeAt(ivec3(a.xy,b.z),n),cubeAt(ivec3(b.x,a.y,b.z),n),f.x);
    vec3 x11=mix(cubeAt(ivec3(a.x,b.yz),n),cubeAt(b,n),f.x);
    vec3 outColor=mix(mix(x00,x10,f.y),mix(x01,x11,f.y),f.z);
    return mix(c,outColor+(c-k),u.v[69]);
}
void main() {
    uint i=index1D(); if(i>=m.v[0]) return;
#ifdef SPK_FLOAT_SOURCE
    // Decode headroom must reach exposure/curves before the common UNORM16
    // output boundary. Packing this source first would destroy recoverable light.
    vec3 c=vec3(src.v[3u*i],src.v[3u*i+1u],src.v[3u*i+2u]);
#else
    uint rg=src.v[2u*i],ba=src.v[2u*i+1u];
    vec3 c=vec3(rg&65535u,rg>>16u,ba&65535u)/65535.0;
#endif
#ifdef SPK_DI_VIEW
    c=di_view(c);
#endif
    if(u.v[0]!=0.0) {
        c*=triple(1u);
        if(u.v[4]!=1.0) c=pow(pow(max(c,vec3(0)),vec3(2.2))*u.v[4],vec3(1.0/2.2));
        if(u.v[5]!=0.0) c=(c-u.v[12])*(1.0+u.v[5]*1.2)+u.v[12];
        if(u.v[6]!=0.0) c=pow(max(c,vec3(0)),vec3(1.0/(1.0+u.v[6]*0.8)));
        float l=tone(luma(c));
        if(u.v[9]!=0.0) c+=u.v[9]*0.25*(1.0-l)*(1.0-l)*(1.0-c);
        if(u.v[8]!=0.0) c+=u.v[8]*0.25*l*l*(u.v[8]>0.0?1.0-c:c);
        c=(c-u.v[10])/max(1.0-u.v[10]-u.v[11],0.05);
        l=luma(c); c=l+(c-l)*u.v[7];
        if (u.v[32]!=0.0||u.v[33]!=0.0||u.v[34]!=0.0) c=colorTools(c,l);
        float ls=clamp(tone(l),0.0,1.0),ws=(1.0-ls)*(1.0-ls),wh=ls*ls,wm=max(1.0-ws-wh,0.0);
        c+=triple(16u)+triple(19u)*ws+triple(22u)*wm+triple(25u)*wh;
        c*=1.0+u.v[28]+u.v[29]*ws+u.v[30]*wm+u.v[31]*wh;
        if(u.v[15]!=0.0) {
            c=clamp(c,0.0,1.0); float ly=luma(c),ly2=curve(ly,1u);
            c*=ly>1e-4?ly2/ly:1.0; c=clamp(c,0.0,1.0);
            c=vec3(curve(c.r,0u),curve(c.g,0u),curve(c.b,0u));
            c=vec3(curve(c.r,2u),curve(c.g,3u),curve(c.b,4u));
        }
        if(u.v[13]!=0.0) {
            vec2 uv=(vec2(i%m.v[1],i/m.v[1])+0.5)/vec2(m.v[1],m.v[2]);
            float fall=smoothstep(u.v[14]*1.2,1.5,length((uv-0.5)*2.0));
            c*=1.0+u.v[13]*fall*0.9;
        }
        if (u.v[68]>1.0) c=cubeGrade(c);
    }
    c=floor(clamp(c,0.0,1.0)*65535.0+0.5)/65535.0;
    dst.v[3u*i]=c.r; dst.v[3u*i+1u]=c.g; dst.v[3u*i+2u]=c.b;
}
