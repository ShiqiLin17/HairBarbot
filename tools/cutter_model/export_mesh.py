import sys, numpy as np, fast_simplification
from OCP.STEPCAFControl import STEPCAFControl_Reader
from OCP.TDocStd import TDocStd_Document
from OCP.TCollection import TCollection_ExtendedString
from OCP.XCAFDoc import XCAFDoc_DocumentTool
from OCP.TDF import TDF_Label
from OCP.OCP.collections import Sequence_TDF_Label as Seq
from OCP.TDataStd import TDataStd_Name
from OCP.TopLoc import TopLoc_Location
from OCP.BRepMesh import BRepMesh_IncrementalMesh
from OCP.TopExp import TopExp_Explorer
from OCP.TopAbs import TopAbs_FACE, TopAbs_REVERSED
from OCP.TopoDS import TopoDS
from OCP.BRep import BRep_Tool
doc=TDocStd_Document(TCollection_ExtendedString("d"))
r=STEPCAFControl_Reader(); r.SetNameMode(True); r.ReadFile(sys.argv[1]); r.Transfer(doc)
st=XCAFDoc_DocumentTool.ShapeTool_s(doc.Main())
def name(l):
    a=TDataStd_Name(); return a.Get().ToExtString() if l.FindAttribute(TDataStd_Name.GetID_s(),a) else "?"
leaves=[]
def walk(l,loc,path):
    if st.IsAssembly_s(l):
        cs=Seq(); st.GetComponents_s(l,cs)
        for i in range(1,cs.Length()+1):
            c=cs.Value(i); ref=TDF_Label(); st.GetReferredShape_s(c,ref)
            walk(ref,loc.Multiplied(st.GetLocation_s(c)),path+[name(l)])
    else: leaves.append((name(l),path,st.GetShape_s(l).Moved(loc)))
roots=Seq(); st.GetFreeShapes(roots)
for i in range(1,roots.Length()+1): walk(roots.Value(i),TopLoc_Location(),[])
GROUPS={
 'yellow':(0.95,0.78,0.10),'black':(0.12,0.12,0.13),'grey':(0.62,0.64,0.67),'white':(0.93,0.93,0.91),
 'guard':(0.62,0.64,0.67)}
# Parts that slide out with the guard. They go to their own file (cutter_guard.obj, next to cutter.obj;
# ModelIO merges all objects of one OBJ into one mesh) so the app can move them to the measured length. In the CAD the guard is at home (1/2" = 12.7 mm, at the hard stop).
GUARD_PARTS=('guard_long_with_nut_and_fsr','fsr_pucks','bottom_pad_bar','top_pad_plug')
def group(n,path):
    if any('esp32_board' in p for p in path+[n]): return None
    if n.startswith(('imu_headers','bno085','fsr_sensors','home_microswitch','m4_nut','n20_with','maker_esp32_board')): return None
    if any(p.startswith(GUARD_PARTS) for p in path+[n]): return 'guard'
    if n=='flowbee_yellow_body': return 'yellow'
    if n.startswith('flowbee_black_chassis'): return 'black'
    if n.startswith('tag_plate'): return 'white'
    return 'grey'
acc={g:([],[]) for g in GROUPS}; cnt={}
for n,path,s in leaves:
    g=group(n,path)
    if g is None: continue
    BRepMesh_IncrementalMesh(s,0.3,False,0.5,True)
    V,F=acc[g]
    ex=TopExp_Explorer(s,TopAbs_FACE)
    while ex.More():
        f=TopoDS.Face(ex.Current()); loc=TopLoc_Location()
        tri=BRep_Tool.Triangulation_s(f,loc)
        if tri is not None:
            T=loc.Transformation(); base=sum(len(v) for v in V)
            pts=[]
            for i in range(1,tri.NbNodes()+1):
                p=tri.Node(i).Transformed(T); pts.append((p.X(),p.Y(),p.Z()))
            rev=f.Orientation()==TopAbs_REVERSED
            tris=[]
            for i in range(1,tri.NbTriangles()+1):
                a,b,c=tri.Triangle(i).Get()
                tris.append((a-1,c-1,b-1) if rev else (a-1,b-1,c-1))
            off=sum(len(x) for x in V)
            V.append(np.array(pts)); F.append(np.array(tris)+off)
        ex.Next()
    cnt[g]=cnt.get(g,0)+1
print(cnt)
out=open(sys.argv[2],'w'); mtl=open(sys.argv[2].replace('.obj','.mtl'),'w')
outs={}
for name in ('main','guard'):
    o=out if name=='main' else open(sys.argv[2].replace('.obj','_guard.obj'),'w')
    o.write("# HairBarbot cutter%s, simplified from Complete_Hairbarbot_Cutter_CAD_Assembly.step\n# Units: meters. Cutter frame = CAD assembly origin.%s\nmtllib cutter.mtl\n"
            % (" guard" if name=='guard' else "", " Guard at home (1/2\" = 12.7 mm)." if name=='guard' else ""))
    outs[name]=[o,0]
total=0
for g,(V,F) in acc.items():
    if not V: continue
    v=np.vstack(V)/1000.0; f=np.vstack(F)
    # weld duplicate vertices so decimation works across face seams
    vr=np.round(v,6); u,inv=np.unique(vr,axis=0,return_inverse=True); f=inv.ravel()[f]
    f=f[(f[:,0]!=f[:,1])&(f[:,1]!=f[:,2])&(f[:,0]!=f[:,2])]
    target={'yellow':0.85,'black':0.85,'grey':0.85,'white':0.0,'guard':0.85}[g]
    if target>0 and len(f)>2000:
        u2,f2=fast_simplification.simplify(u.astype(np.float32),f.astype(np.int64),target_reduction=target)
    else: u2,f2=u,f
    print(g,len(f),'->',len(f2)); total+=len(f2)
    c=GROUPS[g]; mtl.write(f"newmtl {g}\nKd {c[0]} {c[1]} {c[2]}\nKa 0 0 0\nKs 0.2 0.2 0.2\nNs 30\n\n")
    o,vo=outs['guard' if g=='guard' else 'main']
    o.write(f"o {g}\nusemtl {g}\n")
    for p in u2: o.write("v %.5f %.5f %.5f\n"%tuple(p))
    for t in f2: o.write("f %d %d %d\n"%(t[0]+1+vo,t[1]+1+vo,t[2]+1+vo))
    outs['guard' if g=='guard' else 'main'][1]=vo+len(u2)
print('total tris',total)
