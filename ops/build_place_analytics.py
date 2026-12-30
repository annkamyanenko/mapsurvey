#!/usr/bin/env python3
'''Private, read-only snapshot analysis. No network. Inputs: compact answers.z and exact WGS84 GeoJSON; outputs private XLSX and PNG. Requires openpyxl/matplotlib. Do not upload raw inputs or reports publicly.'''
import argparse,collections,datetime,hashlib,json,math,os,statistics,zlib
from pathlib import Path
from zoneinfo import ZoneInfo
from openpyxl import Workbook,load_workbook
from openpyxl.styles import Font,PatternFill,Alignment
from openpyxl.utils import get_column_letter
from openpyxl.drawing.image import Image as XLImage
import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
from matplotlib.path import Path as MPLPath
from matplotlib.patches import PathPatch
from matplotlib.lines import Line2D
from matplotlib.ticker import FormatStrFormatter
os.umask(0o077)
SCHEMA='ppgis-analytics-v2'; BOUNDARY_SHA='0d519beeb992be5a26e97046de2a9a73582f24e598e4ca87f02f1b22217e0fff'
DARK='183C3D'; LIGHT='E5F0ED'; GOLD='F4EADB'
VALUE_KEY='Что делает это место значимым для вас?'
VALUES=['Эстетическая ценность — красивые пейзажи, виды, закаты','Культурное наследие — история места, памятники, культурные традиции','Познание природы — наблюдение за природой, изучение животных и растений','Духовная ценность — духовные переживания, размышления, созерцание','Вдохновение — творчество, фотография, новые идеи','Биоразнообразие — разнообразие растений, животных и птиц','Природная значимость — ценность природы и природного ландшафта самих по себе','Социальные связи — общение, встречи с друзьями, семейный отдых','Рекреация — прогулки, рыбалка, купание, спорт, выгул собаки']
def sha(raw):return hashlib.sha256(raw).hexdigest()
def msk(t):return datetime.datetime.fromisoformat(t).astimezone(ZoneInfo('Europe/Moscow')).strftime('%Y-%m-%d %H:%M:%S МСК') if t else '–'
def read_boundary(path,expected):
 raw=path.read_bytes();assert sha(raw)==expected,'Boundary version/hash changed: explicitly verify new boundary before proceeding'
 g=json.loads(raw);assert g['type']=='FeatureCollection' and len(g['features'])==1
 p=g['features'][0]['geometry'];assert p['type']=='MultiPolygon' and p['coordinates'];return p['coordinates'],sha(raw)
def ring_loc(x,y,ring):
 # OGC covers semantics: point on exterior OR hole edge belongs to polygon.
 inside=False
 for (ax,ay,*_),(bx,by,*_) in zip(ring,ring[1:]):
  dx,dy=bx-ax,by-ay;length=math.hypot(dx,dy)
  if length>0 and abs(dx*(y-ay)-dy*(x-ax))<=1e-10*length and min(ax,bx)-1e-10<=x<=max(ax,bx)+1e-10 and min(ay,by)-1e-10<=y<=max(ay,by)+1e-10:return 0
  if (ay>y)!=(by>y) and x<ax+(y-ay)*dx/dy:inside=not inside
 return 1 if inside else -1
def covers(polys,x,y):
 for poly in polys:
  shell=ring_loc(x,y,poly[0])
  if shell==0:return True
  if shell<0:continue
  holes=[ring_loc(x,y,r) for r in poly[1:]]
  if 0 in holes or 1 not in holes:return True
 return False
def read_snapshot(path):
 raw=path.read_bytes(); p=json.loads(zlib.decompress(raw));assert isinstance(p['exported_at'],str) and len(p['general'])==7 and len(p['card'])==14
 assert len(set(p['general']))==7 and len(set(p['card']))==14
 s={r[0]:r for r in p['sessions']};assert len(s)==len(p['sessions']);assert len({r[1] for r in p['points']})==len(p['points'])
 counts=collections.Counter(q[0] for q in p['points'])
 for a in s.values():assert len(a)==7 and a[1] in ('external','researcher') and isinstance(a[2],bool) and len(a[6])==7 and counts[a[0]]==a[5],'Malformed compact export'
 statuses=p.get('session_status')
 if statuses is None:
  statuses={str(a[0]):('researcher_pilot' if a[1]=='researcher' else 'submitted' if a[4] else 'legacy_saved_unconfirmed') for a in s.values()}
 p['session_status']=statuses
 assert set(statuses)=={str(i) for i in s}
 for k,st in statuses.items():
  a=s[int(k)];assert st in ('researcher_pilot','submitted','saved_checkpoint','legacy_saved_unconfirmed')
  assert (st=='researcher_pilot')==(a[1]=='researcher')
  if a[1]=='external':assert (st=='submitted')==bool(a[4])
 for q in p['points']:assert len(q)==5 and q[0] in s and len(q[4])==14 and all(math.isfinite(z) for z in q[2:4]) and -180<=q[2]<=180 and -90<=q[3]<=90
 return p,s,sha(raw)
def values(v):
 # Mapsurvey export.py joins multichoice labels with '; '. Labels do not contain semicolons in schema v1.
 if v is None or v=='':return set()
 if isinstance(v,str):return set(z.strip() for z in v.split('; ') if z.strip())
 if isinstance(v,list):return set(v)
 raise ValueError('Unexpected multichoice export type')
def add_table(w,heads,rows,widths):
 w.sheet_view.showGridLines=False;w.freeze_panes='B2';w.append(heads);w.row_dimensions[1].height=48
 for j,c in enumerate(w[1],1):c.fill=PatternFill('solid',fgColor=DARK);c.font=Font(color='FFFFFF',bold=True);c.alignment=Alignment(wrap_text=True,vertical='center');w.column_dimensions[get_column_letter(j)].width=widths[j-1]
 for i,row in enumerate(rows,2):
  assert len(row)==len(heads)
  for j,v in enumerate(row,1):
   c=w.cell(i,j,v);c.alignment=Alignment(wrap_text=True,vertical='center');c.font=Font(name='Calibri',size=11,color='263532');
   if isinstance(v,str):c.data_type='s'
   if i%2==0:c.fill=PatternFill('solid',fgColor=LIGHT)
  w.row_dimensions[i].height=max(29,min(100,max((len(str(v or ''))//max(10,widths[j])+1)*17 for j,v in enumerate(row))))
 w.auto_filter.ref=w.dimensions

def pct(k,n):return round(100*k/n,1) if n else None

def draw_map(path,polys,pts,scope,bu):
 fig,ax=plt.subplots(figsize=(11,6.7),dpi=160);fig.patch.set_facecolor('#fbfcfb');ax.set_facecolor('#f2f5f2')
 coords=[]
 for p in polys:
  vs=[];cs=[]
  for r in p:
   rr=[(x,y) for x,y,*_ in r];coords.extend(rr);vs.extend(rr);cs.extend([MPLPath.MOVETO]+[MPLPath.LINETO]*(len(rr)-2)+[MPLPath.CLOSEPOLY])
  ax.add_patch(PathPatch(MPLPath(vs,cs),facecolor='#d9eae4',edgecolor='#1c7463',lw=.6,zorder=1))
 # No network requests or basemap calls; only local exact geometry and points.
 for e in pts:
  coords.append((e['lon'],e['lat'])); color='#166c58' if e['inside'] else '#ba4c21';author=e['group']=='researcher'
  ax.scatter(e['lon'],e['lat'],s=60 if not author else 85,marker='D' if author else 'o',facecolors='none' if author else color,edgecolors=color,linewidths=1.5,zorder=3)
  # Labels are placed after fixing the final viewport.
 # Keep all points visible, using lon/lat and latitude-adjusted aspect rather than fake scale.
 xs=[x for x,y in coords];ys=[y for x,y in coords];dx=max(xs)-min(xs);dy=max(ys)-min(ys);ax.set_xlim(min(xs)-max(dx*.07,.003),max(xs)+max(dx*.07,.003));ax.set_ylim(min(ys)-max(dy*.12,.003),max(ys)+max(dy*.12,.003));ax.set_aspect(1/max(.05,math.cos(math.radians((min(ys)+max(ys))/2))));ax.grid(alpha=.15);ax.xaxis.set_major_formatter(FormatStrFormatter('%.3f'));ax.yaxis.set_major_formatter(FormatStrFormatter('%.3f'));ax.set_xlabel('Долгота WGS84');ax.set_ylabel('Широта WGS84');ax.set_title('Значимые места · внутри и вне территории исследования',loc='left',fontweight='bold',pad=18,color='#153c37')
 handles=[Line2D([0],[0],marker='o',color='none',markerfacecolor='#166c58',markeredgecolor='#166c58',label='Внешнее сохранённое место, внутри'),Line2D([0],[0],marker='o',color='none',markerfacecolor='#ba4c21',markeredgecolor='#ba4c21',label='Внешнее сохранённое место, вне'),Line2D([0],[0],marker='D',color='none',markerfacecolor='none',markeredgecolor='#166c58',label='Авторская проба (цвет = попадание)'),Line2D([0],[0],color='#1c7463',label='Точная граница исследования')]
 ax.legend(handles=handles,loc='upper right',fontsize=8,framealpha=.95);fig.text(.08,.02,'ПРИВАТНО · '+scope+' · контур SHA256 '+bu[:12]+'… · идентификаторы мест, не имена.',fontsize=8,color='#536662');fig.tight_layout(rect=(0,.06,1,1));fig.canvas.draw()
 # Avoid overlapping labels in clustered places. For large samples keep markers and use workbook IDs.
 if len(pts)<=40:
  px=[ax.transData.transform((e['lon'],e['lat'])) for e in pts];seen=[];scale=fig.dpi/72
  for e,(xx,yy) in zip(pts,px):
   name='М'+str(e['id']);w=(len(name)*5.2+6)*scale;h=11*scale
   candidates=[(8,8),(8,-18),(-33,8),(-34,-18),(13,24),(-38,24),(12,-32),(-40,-32),(25,40),(-50,40),(25,-45),(-50,-45)]
   def box(off):return (xx+off[0]*scale,yy+off[1]*scale,xx+off[0]*scale+w,yy+off[1]*scale+h)
   def score(off):
    z=box(off); overlap=lambda a,b: not (a[2]<b[0] or b[2]<a[0] or a[3]<b[1] or b[3]<a[1]);return 1000*sum(overlap(z,b) for b in seen)+400*sum(overlap(z,(x-8,y-8,x+8,y+8)) for x,y in px)+abs(off[0])+abs(off[1])
   off=min(candidates,key=score);seen.append(box(off));ax.annotate(name,xy=(e['lon'],e['lat']),xytext=off,textcoords='offset points',fontsize=8,color='#143733',zorder=4,arrowprops=dict(arrowstyle='-',lw=.45,color='#536662') if abs(off[0])+abs(off[1])>25 else None)
 fig.savefig(path,dpi=160);plt.close(fig)

def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--snapshot',type=Path,required=True);p.add_argument('--boundary',type=Path,required=True);p.add_argument('--out',type=Path,required=True);p.add_argument('--boundary-sha',default=BOUNDARY_SHA);p.add_argument('--activation',default='30.12.2026 около 05:27 МСК; легенда перенесена 05:37 МСК (подтверждено)');a=p.parse_args();a.out.mkdir(mode=0o700,parents=True,exist_ok=True)
 x,by,source_hash=read_snapshot(a.snapshot);polys,bhash=read_boundary(a.boundary,a.boundary_sha);labels=x['card'];vi=next(i for i,s in enumerate(labels) if s.startswith(VALUE_KEY));ratings=[(i,s) for i,s in enumerate(labels) if s[:2] in [str(j)+'.' for j in range(1,10)]];assert len(ratings)==9
 pts=[]
 for r in x['points']:
  s=by[r[0]]; cats=values(r[4][vi]);unknown=cats-set(VALUES)
  if unknown:raise ValueError('Unknown value labels — review questionnaire version before interpreting (no answer content logged)')
  pts.append(dict(sid=r[0],id=r[1],lon=r[2],lat=r[3],inside=covers(polys,r[2],r[3]),group=s[1],state=x['session_status'][str(s[0])],complete=s[2],values=cats,ratings=[None if r[4][i] in ('',None) else int(r[4][i]) for i,_ in ratings]))
 assert all(v is None or 1<=v<=5 for e in pts for v in e['ratings'])
 # Verification and presentation of denominators: session is not verified unique person.
 external=[e for e in pts if e['group']=='external'];author=[e for e in pts if e['group']=='researcher']
 submitted=[e for e in external if e['state']=='submitted'];checkpoints=[e for e in external if e['state']=='saved_checkpoint'];legacy=[e for e in external if e['state']=='legacy_saved_unconfirmed']
 selected=[('Внешние сохранённые · все',external),('Внешние сохранённые · внутри',[e for e in external if e['inside']]),('Анкеты завершены · все',submitted),('Сохранённые карточки · незавершённые',checkpoints),('Ранние без финального подтверждения',legacy),('Авторские пробы · все',author),('Авторские пробы · внутри',[e for e in author if e['inside']])]
 wb=Workbook();summary=wb.active;summary.title='Сводка';summary.sheet_view.showGridLines=False
 for j,w in enumerate((31,15,15,15,15,55),1):summary.column_dimensions[get_column_letter(j)].width=w
 summary.merge_cells('A1:F1');summary['A1']='ЗНАЧИМЫЕ МЕСТА · СВОДКА';summary['A1'].font=Font(size=22,bold=True,color=DARK);summary.row_dimensions[1].height=34
 summary.merge_cells('A2:F2');summary['A2']='Снимок базы: '+msk(x['exported_at'])+' · ПРИВАТНО';summary['A2'].font=Font(size=11,color='536662')
 heads=['Группа','Сеансы','Места','Внутри','Вне','Примечание'];summary.append(heads)
 for e in summary[3]:e.fill=PatternFill('solid',fgColor=DARK);e.font=Font(color='FFFFFF',bold=True);e.alignment=Alignment(wrap_text=True)
 for group,entries,note in [('Внешние · итог',external,'Сумма трёх строк ниже; сеанс не равен уникальному человеку'),('Завершённые анкеты',submitted,'Финальное завершение подтверждено сервером'),('Карточки из незавершённых анкет',checkpoints,'Явно сохранены для исследования, финальная анкета не завершена'),('Ранние без финального подтверждения',legacy,'Полностью сохранённые данные старой версии, отдельно от новых карточек'),('Авторские пробы',author,'Повторные авторские заполнения; отдельно от внешних'),('Всего',pts,'Не объединять группы для вывода о жителях')]:
  summary.append([group,len({e['sid'] for e in entries}),len(entries),sum(e['inside'] for e in entries),sum(not e['inside'] for e in entries),note]);i=summary.max_row;summary.row_dimensions[i].height=45
  for e in summary[i]:e.alignment=Alignment(wrap_text=True,vertical='center');e.fill=PatternFill('solid',fgColor=GOLD if group.startswith('Автор') else LIGHT)
 notes=['Граница — точный контур южной ветви поймы Урала, 7907.gpkg × 2162.gpkg, локальный разрез 51,787526° с. ш.','Попадание рассчитано ретроспективно для всех экспортированных точек; точка на контуре входит. Отмеченные вне границы места НЕ удалены.','Единица пространственного анализа — полностью сохранённая карточка места. Завершение анкеты отмечается отдельно. Неотправленные черновики не включены, пропуски авторских проб сохранены. Показатель завершения всех начатых опросов из этой выгрузки не вычисляется.','Выборка добровольная, малая, неслучайная. Нельзя считать репрезентативной. Участники могут отметить несколько мест; число точек не равно числу людей.','Лист «Ценности»: доли по местам и по сеансам с ответом отдельно; сумма долей >100% допустима для множественного выбора. Лист «Шкала» — отдельные утверждения, без объединенного индекса.']
 for i,n in enumerate(notes,summary.max_row+2):summary.merge_cells(start_row=i,start_column=1,end_row=i,end_column=6);c=summary.cell(i,1,n);c.alignment=Alignment(wrap_text=True,vertical='center');c.font=Font(size=11,color='405151');summary.row_dimensions[i].height=46
 rows=[]
 for group,entries in selected:
  valid=[e for e in entries if e['values']];valid_sessions={e['sid'] for e in valid}
  for v in VALUES:
   pv=[e for e in valid if v in e['values']];ns=len({e['sid'] for e in pv});rows.append([group,v,len(entries),len(valid),len(pv),pct(len(pv),len(valid)),len({e['sid'] for e in entries}),len(valid_sessions),ns,pct(ns,len(valid_sessions))])
 add_table(wb.create_sheet('Ценности'),['Срез','Ценность','Все места','Места с ответом','Места с ценностью','% мест с ответом','Все сеансы','Сеансы с ответом','Сеансы с ценностью','% сеансов с ответом'],rows,[32,65,13,16,16,17,13,17,17,17])
 rat=[]
 for group,entries in selected:
  for i,(_,label) in enumerate(ratings):
   vv=[e['ratings'][i] for e in entries if e['ratings'][i] is not None];n=collections.Counter(vv);rat.append([group,label,len(entries),len(vv),len(entries)-len(vv),*[n[j] for j in range(1,6)],statistics.median(vv) if vv else None])
 add_table(wb.create_sheet('Шкала'),['Срез','Утверждение','Все места','Ответов','Пропусков','1','2','3','4','5','Медиана'],rat,[32,72,13,11,13,8,8,8,8,8,13])
 add_table(wb.create_sheet('Пространственная проверка'),['ID анкеты','ID места','Источник','Статус анкеты','Все обязательные заполнены','Отношение к границе','Число выбранных ценностей'],[[e['sid'],e['id'],'Авторская проба' if e['group']=='researcher' else 'Внешняя',{'researcher_pilot':'Авторская проба','submitted':'Завершена','saved_checkpoint':'Карточка сохранена, анкета не завершена','legacy_saved_unconfirmed':'Ранняя без финального подтверждения'}[e['state']],e['complete'],'Внутри/на границе' if e['inside'] else 'Вне',len(e['values'])] for e in pts],[16,16,25,37,24,24,22]);
 # Data dictionary and reproducibility journal; no raw narrative or demographics exported.
 journal=[['29.12.2026','Структура текущего опроса','7 общих; 1 карта (мин. 1 точка); 14 обязательных на каждое место. Ранняя авторская версия допускала пропуски. Сравнение ранних проб и внешних не эквивалентно.'],['30.12.2026','Утвержден контур','Максимальный фактический охват 29.04.2024 (7907.gpkg) × граница г. Оренбург (2162.gpkg, fid1304), исключена Сакмара; площадь 55,666583 км²; 18 частей. Не нормативная зона затопления 1%.'],[a.activation,'Показ контура респонденту','Как минимум одна внешняя анкета прошла до публикации контура. Экспорт не содержит индивидуальной версии показа; нельзя утверждать, кто именно видел границу.'],[msk(x['exported_at']),'Снимок',f'Отдельно финальное завершение и карточки незавершённых анкет; авторские пробы с точками. Авторских сеансов с пропусками: {sum(s[1]=="researcher" and not s[2] for s in by.values())}. SHA256: {source_hash}'],['Контур','Система и контроль',f'WGS84; точная версия SHA256: {bhash}. Проверка point-in-polygon с включением границы, включая отверстия.'],['Следующая версия','Методика','После завершения текущего сбора: согласовать возраст/согласие, уточнить близость к пойме и географию проживания, опцию «нет значимых мест», отдельные вопросы «сохранить» и «изменить». Не смешивать версии.'],['Следующая версия','Анализ','Сначала описательные показатели; при более крупной выборке обосновать шкалы и учет вложенности точек в сеансы. Отдельно фиксировать географические исключения и причину.'],['30.12.2026, 16:47 МСК','Резервирование','Резервное копирование установлено; иных выводов о проверке восстановления из этого снимка нет.'],['30.12.2026, 16:57 МСК','Техническое исправление завершения','Развернута фиксация завершения после последнего POST; вопросы, варианты и шкалы не изменены. Финальное завершение теперь отмечено в той же транзакции.'],['Скрипт','Версия',SCHEMA+'; только локальные входы, без сети. Свободные ответы и демография не копируются в сводку.']]
 add_table(wb.create_sheet('Журнал и методика'),['Дата / версия','Событие','Описание'],journal,[30,33,115])
 mp=a.out/'Значимые_места_локальная_карта.png';draw_map(mp,polys,pts,msk(x['exported_at']),bhash)
 wm=wb.create_sheet('Карта');wm.sheet_view.showGridLines=False;wm['A1']='ПРИВАТНАЯ КАРТА · точный контур, без внешнего картографического сервиса';wm['A1'].font=Font(bold=True,size=15,color=DARK);im=XLImage(str(mp));ratio=im.height/im.width;im.width=1000;im.height=int(1000*ratio);wm.add_image(im,'A3')
 out=a.out/'Значимые_места_аналитика.xlsx';wb.save(out);verify=load_workbook(out,read_only=True);assert verify['Пространственная проверка'].max_row==len(pts)+1;assert verify['Ценности'].max_row==1+len(selected)*len(VALUES);assert len(verify.sheetnames)==6;assert all(c.data_type!='f' for w in verify for row in w for c in row);verify.close()
 print('Verified private workbook:',out,'snapshot',msk(x['exported_at']),'sessions',len(by),'points',len(pts),'groups',[(g,len(e),sum(t['inside'] for t in e)) for g,e in selected])
if __name__=='__main__':main()
